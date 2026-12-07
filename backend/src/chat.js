const router = require('express').Router();
const express = require('express');
const fs = require('fs/promises');
const path = require('path');
const crypto = require('crypto');
const rateLimit = require('express-rate-limit');
const { pool, requireAuth } = require('./db');
const push = require('./push');
const { redis } = require('./db');
const wordfilter = require('./wordfilter');
const { AVATAR_DIR } = require('./avatars');

// Voice messages: private files, only the two people in the chat (and admins, after a report) can play them.
const VOICE_DIR = path.join(AVATAR_DIR, 'chat-voice');
const VOICE_MAX_SECONDS = Number(process.env.CHAT_VOICE_MAX_SECONDS || 30);
const VOICE_MAX_BYTES = 600 * 1024; // 30 s of 64 kbit/s AAC is about 240 KB
const isM4a = (b) => b.length > 12 && b.toString('ascii', 4, 8) === 'ftyp'; // MP4/M4A container
// Length of an M4A from its 'mvhd' box, in seconds (null if it can't be read)
function m4aSeconds(b) {
  const i = b.indexOf('mvhd');
  if (i < 0 || i + 32 > b.length) return null;
  const v = b[i + 4];
  const scale = v === 1 ? b.readUInt32BE(i + 24) : b.readUInt32BE(i + 16);
  const dur = v === 1 ? Number(b.readBigUInt64BE(i + 28)) : b.readUInt32BE(i + 20);
  return scale ? dur / scale : null;
}
const voiceLabel = (secs) => `🎤 Voice message (${Math.floor(secs / 60)}:${String(secs % 60).padStart(2, '0')})`;

// Illegal / abusive words: the message is not sent. 3 strikes within 7 days and a user is blocked automatically.
const STRIKES_TO_BLOCK = Number(process.env.CHAT_STRIKES_TO_BLOCK || 3);


const MESSAGE_COST = Number(process.env.CHAT_COST_PAISE || 5); // paise (Rs 0.05 = 0.15 coins), charged to the user for each message they send. Hosts reply free.
const HOST_EARN = Number(process.env.CHAT_HOST_EARN_PAISE || 50); // most a host can receive per message; she never gets more than the message costs, so today she gets all 5 paise
const MAX_LEN = 500;
// "Best Friend" badge: shown on both sides once a user and a host have talked this many minutes in total
// (all their answered calls added together, free minutes included). Change BEST_FRIEND_MINUTES in .env.
const BEST_FRIEND_SECONDS = Number(process.env.BEST_FRIEND_MINUTES || 45) * 60;
// online / busy / offline for a host, the same three states as the Call tab
const hostStatus = async (row) => (!row.is_online ? 'offline'
  : row.manual_busy || (await redis.exists(`partner:busy:${row.id}`)) ? 'busy' : 'online');
// Same rule as profiles: no phone numbers, handles or links, so hosts and users can't move off-platform
const LEAKS = /(\+?\d[\d\s-]{6,}\d|@|https?:|www\.)/i;

const sendLimit = rateLimit({ windowMs: 60 * 1000, limit: 30, keyGenerator: (req) => req.auth?.id || req.ip, validate: false,
  message: { error: 'You are sending too fast. Please slow down.' } });

// Who is on each side of a thread, from the caller's point of view
const sides = (req, otherId) => (req.auth.role === 'user'
  ? { userId: req.auth.id, partnerId: otherId } : { userId: otherId, partnerId: req.auth.id });

async function isBlocked(a, b) {
  return (await pool.query(
    'SELECT 1 FROM blocks WHERE (blocker_id=$1 AND blocked_id=$2) OR (blocker_id=$2 AND blocked_id=$1)', [a, b])).rowCount > 0;
}

// Delivered tick: anything sent to me that my app has now fetched
async function markDelivered(req, otherId) {
  const mine = req.auth.role === 'user' ? 'user_id' : 'partner_id';
  const other = req.auth.role === 'user' ? 'partner_id' : 'user_id';
  if (otherId) {
    await pool.query(`UPDATE messages SET delivered_at=now() WHERE ${mine}=$1 AND ${other}=$2 AND sender_id<>$1 AND delivered_at IS NULL`, [req.auth.id, otherId]);
  } else {
    await pool.query(`UPDATE messages SET delivered_at=now() WHERE ${mine}=$1 AND sender_id<>$1 AND delivered_at IS NULL`, [req.auth.id]);
  }
}

// Inbox: one row per conversation, newest first
router.get('/threads', requireAuth(['user', 'partner']), async (req, res) => {
  await markDelivered(req).catch(() => {});
  const mine = req.auth.role === 'user' ? 'user_id' : 'partner_id';
  const other = req.auth.role === 'user' ? 'partner_id' : 'user_id';
  const { rows } = await pool.query(
    `SELECT t.other_id AS id, a.display_name AS name, a.avatar_url, t.last_body, t.last_at, t.unread,
           (SELECT COALESCE(SUM(c.billed_seconds), 0) FROM calls c
             WHERE c.${mine} = $1 AND c.${other} = t.other_id AND c.started_at IS NOT NULL) >= $2 AS best_friend,
           p.is_online, p.manual_busy
       FROM (
         SELECT ${other} AS other_id,
                (ARRAY_AGG(body ORDER BY id DESC))[1] AS last_body,
                MAX(created_at) AS last_at,
                COUNT(*) FILTER (WHERE sender_id <> $1 AND read_at IS NULL)::int AS unread
           FROM messages WHERE ${mine} = $1 GROUP BY ${other}
       ) t JOIN accounts a ON a.id = t.other_id
       LEFT JOIN partner_profiles p ON p.account_id = t.other_id
      WHERE NOT a.is_blocked
        AND NOT EXISTS (SELECT 1 FROM blocks b WHERE (b.blocker_id=$1 AND b.blocked_id=t.other_id) OR (b.blocker_id=t.other_id AND b.blocked_id=$1))
      ORDER BY t.last_at DESC LIMIT 100`, [req.auth.id, BEST_FRIEND_SECONDS]);
  const isUser = req.auth.role === 'user';
  // a user's photo is private to them; hosts only ever see an initial.
  // Users also see whether each host is online, busy or offline.
  res.json(await Promise.all(rows.map(async ({ is_online, manual_busy, ...r }) => ({
    ...r,
    avatar_url: isUser ? r.avatar_url : null,
    ...(isUser ? { status: await hostStatus({ id: r.id, is_online, manual_busy }) } : {}),
  }))));
});

router.get('/unread', requireAuth(['user', 'partner']), async (req, res) => {
  await markDelivered(req).catch(() => {}); // the home screen polls this, so a message counts as delivered once their app is open
  const mine = req.auth.role === 'user' ? 'user_id' : 'partner_id';
  const r = await pool.query(`SELECT COUNT(*)::int AS n FROM messages WHERE ${mine}=$1 AND sender_id<>$1 AND read_at IS NULL`, [req.auth.id]);
  res.json({ unread: r.rows[0].n });
});

// Chat screen header: is this person a "Best Friend" (45+ minutes of calls together), and, for users, is the host online?
router.get('/:otherId/info', requireAuth(['user', 'partner']), async (req, res) => {
  if (!/^[0-9a-f-]{36}$/i.test(req.params.otherId)) return res.status(404).json({ error: 'not found' });
  const { userId, partnerId } = sides(req, req.params.otherId);
  const t = (await pool.query(
    `SELECT COUNT(*)::int AS n, COALESCE(SUM(billed_seconds), 0)::int AS secs
       FROM calls WHERE user_id=$1 AND partner_id=$2 AND started_at IS NOT NULL`, [userId, partnerId])).rows[0];
  const out = { bestFriend: t.secs >= BEST_FRIEND_SECONDS, calls: t.n, minutes: Math.floor(t.secs / 60), bestFriendMinutes: BEST_FRIEND_SECONDS / 60 };
  if (req.auth.role === 'user') {
    const p = (await pool.query('SELECT is_online, manual_busy FROM partner_profiles WHERE account_id=$1', [partnerId])).rows[0];
    out.status = p ? await hostStatus({ id: partnerId, ...p }) : 'offline';
  }
  res.json(out);
});

// Messages in a thread. ?after=<id> returns only newer ones (polling). Opening a thread marks theirs as read.
router.get('/:otherId/messages', requireAuth(['user', 'partner']), async (req, res) => {
  const { userId, partnerId } = sides(req, req.params.otherId);
  const after = parseInt(req.query.after, 10) || 0;
  await pool.query(
    `UPDATE messages SET read_at=now(), delivered_at=COALESCE(delivered_at, now())
      WHERE user_id=$1 AND partner_id=$2 AND sender_id<>$3 AND read_at IS NULL`, [userId, partnerId, req.auth.id]);
  const { rows } = await pool.query(
    `SELECT id, body, created_at, gift_key, kind, audio_secs, (sender_id = $3) AS mine,
            CASE WHEN sender_id = $3 THEN (CASE WHEN read_at IS NOT NULL THEN 'read' WHEN delivered_at IS NOT NULL THEN 'delivered' ELSE 'sent' END) END AS tick
       FROM messages
      WHERE user_id=$1 AND partner_id=$2 AND id > $4 ORDER BY id DESC LIMIT 100`, [userId, partnerId, req.auth.id, after]);
  // messages.id is BIGSERIAL, which Postgres hands over as text. The apps need a number.
  res.json(rows.reverse().map((m) => ({ ...m, id: Number(m.id) })));
});

// Ticks on my own messages: the newest of my messages they have received and read. The app polls this with the
// messages, so ticks on bubbles already on screen turn into double / blue ticks without reloading the thread.
router.get('/:otherId/ticks', requireAuth(['user', 'partner']), async (req, res) => {
  if (!/^[0-9a-f-]{36}$/i.test(req.params.otherId)) return res.status(404).json({ error: 'not found' });
  const { userId, partnerId } = sides(req, req.params.otherId);
  const r = (await pool.query(
    `SELECT COALESCE(MAX(id) FILTER (WHERE delivered_at IS NOT NULL), 0)::bigint AS delivered,
            COALESCE(MAX(id) FILTER (WHERE read_at IS NOT NULL), 0)::bigint AS read
       FROM messages WHERE user_id=$1 AND partner_id=$2 AND sender_id=$3`, [userId, partnerId, req.auth.id])).rows[0];
  res.json({ deliveredUpTo: Number(r.delivered), readUpTo: Number(r.read) });
});

// Play a voice message: only the two people in this chat
router.get('/:otherId/voice/:id', requireAuth(['user', 'partner']), async (req, res) => {
  const { userId, partnerId } = sides(req, req.params.otherId);
  const row = (await pool.query(
    `SELECT audio_file FROM messages WHERE id=$1 AND user_id=$2 AND partner_id=$3 AND kind='voice'`,
    [parseInt(req.params.id, 10) || 0, userId, partnerId])).rows[0];
  if (!row?.audio_file) return res.status(404).json({ error: 'Voice message not found' });
  res.sendFile(path.join(VOICE_DIR, path.basename(row.audio_file)),
    { headers: { 'Content-Type': 'audio/mp4', 'Cache-Control': 'private, no-store', 'X-Content-Type-Options': 'nosniff' } },
    (err) => { if (err && !res.headersSent) res.status(404).json({ error: 'Voice message not found' }); });
});

router.post('/:otherId', requireAuth(['user', 'partner']), sendLimit, async (req, res) => {
  const body = String(req.body.body || '').trim();
  if (!body) return res.status(400).json({ error: 'Type a message' });
  if (body.length > MAX_LEN) return res.status(400).json({ error: `Messages can be up to ${MAX_LEN} characters` });
  if (LEAKS.test(body)) return res.status(400).json({ error: 'Phone numbers, links and handles are not allowed in chat' });
  if (wordfilter.tooManyDigits(body)) return res.status(400).json({ error: 'Numbers are not allowed in chat. You can use up to 2 digits (like your age).' });

  const hit = wordfilter.check(body);
  if (hit && /^[0-9a-f-]{36}$/i.test(req.params.otherId)) {
    const key = `chatstrike:${req.auth.id}`;
    const strikes = await redis.incr(key);
    await redis.expire(key, 7 * 24 * 3600);
    const reason = `[auto-filter] banned word / contact detail "${hit}" (strike ${strikes}): ${body.slice(0, 200)}`;
    if (strikes >= STRIKES_TO_BLOCK) {
      // the person who would have received it is the reporter, so it shows up in the admin Reports list
      await pool.query('INSERT INTO reports (reporter_id, reported_id, reason) VALUES ($1,$2,$3)', [req.params.otherId, req.auth.id, reason]).catch(() => {});
      if (req.auth.role === 'user') {
        await require('./moderation').blockAccount(req.auth.id, {
          reason,
          note: `${STRIKES_TO_BLOCK} warnings for abusive words or sharing contact details in chat.`,
        });
        await redis.del(key);
        return res.status(403).json({ error: 'Your account has been blocked for breaking the chat rules.' });
      }
      await redis.del(key);
    }
    return res.status(400).json({ error: `This message is not allowed (illegal or abusive words, or phone numbers and contact details). Warning ${Math.min(strikes, STRIKES_TO_BLOCK)} of ${STRIKES_TO_BLOCK}: repeated warnings block your account.` });
  }

  return deliver(req, res, { body });
});

// A voice message of up to 30 seconds (M4A/AAC, sent as base64). Costs the same as a text message.
// The word filter can't hear it, so it is kept for admins to play if either person reports the chat.
router.post('/:otherId/voice', requireAuth(['user', 'partner']), sendLimit, express.json({ limit: '1mb' }), async (req, res) => {
  const b64 = req.body.audioBase64;
  if (typeof b64 !== 'string' || b64.length > VOICE_MAX_BYTES * 1.4) return res.status(400).json({ error: `Voice messages can be up to ${VOICE_MAX_SECONDS} seconds` });
  const buf = Buffer.from(b64, 'base64');
  if (buf.length < 800 || buf.length > VOICE_MAX_BYTES || !isM4a(buf)) return res.status(400).json({ error: 'Please record the voice message again' });
  const real = m4aSeconds(buf);
  const secs = Math.round(real ?? Number(req.body.seconds) ?? 0);
  if (!(secs >= 1)) return res.status(400).json({ error: 'That voice message is too short' });
  if (secs > VOICE_MAX_SECONDS + 1) return res.status(400).json({ error: `Voice messages can be up to ${VOICE_MAX_SECONDS} seconds` });
  const seconds = Math.min(secs, VOICE_MAX_SECONDS);

  await fs.mkdir(VOICE_DIR, { recursive: true });
  const file = `${crypto.randomUUID()}.m4a`;
  await fs.writeFile(path.join(VOICE_DIR, file), buf, { mode: 0o600 });
  try {
    const sent = await deliver(req, res, { body: voiceLabel(seconds), kind: 'voice', audioFile: file, audioSecs: seconds });
    if (!sent) await fs.unlink(path.join(VOICE_DIR, file)).catch(() => {});
  } catch (e) {
    await fs.unlink(path.join(VOICE_DIR, file)).catch(() => {});
    throw e;
  }
});

// "Ping": a host who is Online taps the bell in a chat, and the user gets "<name> is online. Call now!" in the
// chat (kind 'host_online', shown as a notice with a call button) and as a phone notification. Free for both.
// Only to users who have messaged her, at most once every CHAT_PING_GAP_MINUTES per user and CHAT_PING_DAILY_LIMIT a day.
const PING_GAP_MIN = Number(process.env.CHAT_PING_GAP_MINUTES || 15);
const PING_DAILY = Number(process.env.CHAT_PING_DAILY_LIMIT || 50);

router.post('/:otherId/ping', requireAuth(['partner']), sendLimit, async (req, res) => {
  const userId = req.params.otherId;
  const hostId = req.auth.id;
  if (!/^[0-9a-f-]{36}$/i.test(userId)) return res.status(404).json({ error: 'Not found' });
  const target = (await pool.query('SELECT id, role, is_blocked FROM accounts WHERE id=$1', [userId])).rows[0];
  if (!target || target.role !== 'user' || target.is_blocked) return res.status(404).json({ error: 'Not found' });
  if (await isBlocked(hostId, userId)) return res.status(403).json({ error: 'You cannot message this person' });
  const started = await pool.query('SELECT 1 FROM messages WHERE user_id=$1 AND partner_id=$2 AND sender_id=$1 LIMIT 1', [userId, hostId]);
  if (!started.rowCount) return res.status(403).json({ error: 'You can ping a user once they have messaged you' });

  const me = (await pool.query(
    `SELECT a.display_name, p.is_online, p.manual_busy FROM accounts a JOIN partner_profiles p ON p.account_id=a.id WHERE a.id=$1`, [hostId])).rows[0];
  if (!me || (await hostStatus({ id: hostId, ...me })) !== 'online') return res.status(400).json({ error: 'Go Online first, then ping.' });

  const gapKey = `chatping:${hostId}:${userId}`;
  if (!(await redis.set(gapKey, '1', 'EX', PING_GAP_MIN * 60, 'NX'))) {
    const left = Math.max(1, Math.ceil((await redis.ttl(gapKey)) / 60));
    return res.status(429).json({ error: `You can ping this user again in ${left} min` });
  }
  const dayKey = `chatping:day:${hostId}:${new Date().toISOString().slice(0, 10)}`;
  const today = await redis.incr(dayKey);
  await redis.expire(dayKey, 26 * 3600);
  if (today > PING_DAILY) {
    await redis.del(gapKey);
    return res.status(429).json({ error: `You have used all ${PING_DAILY} pings for today` });
  }

  const first = String(me.display_name || 'Your friend').split(/\s+/)[0].slice(0, 30);
  const msg = (await pool.query(
    `INSERT INTO messages (user_id, partner_id, sender_id, body, kind) VALUES ($1,$2,$3,$4,'host_online')
     RETURNING id, body, created_at, kind`, [userId, hostId, hostId, `${first} is online. Call now!`])).rows[0];
  push.notifyPing(userId, first, hostId).catch(() => {});
  res.json({ id: Number(msg.id), body: msg.body, created_at: msg.created_at, kind: msg.kind, mine: true, tick: 'sent', pingsLeftToday: Math.max(0, PING_DAILY - today) });
});

// Checks who the message is for, takes the coins and saves it. Returns true if it was sent.
async function deliver(req, res, { body, kind = null, audioFile = null, audioSecs = null }) {
  const { userId, partnerId } = sides(req, req.params.otherId);
  const target = (await pool.query(
    `SELECT a.id, a.role, a.is_blocked, a.display_name, p.kyc FROM accounts a LEFT JOIN partner_profiles p ON p.account_id=a.id WHERE a.id=$1`,
    [req.params.otherId])).rows[0];
  const wantedRole = req.auth.role === 'user' ? 'partner' : 'user';
  if (!target || target.role !== wantedRole || target.is_blocked) { res.status(404).json({ error: 'Not found' }); return false; }
  if (await isBlocked(req.auth.id, target.id)) { res.status(403).json({ error: 'You cannot message this person' }); return false; }

  if (req.auth.role === 'partner') {
    // hosts can reply to users who wrote to them, but not start conversations
    const started = await pool.query('SELECT 1 FROM messages WHERE user_id=$1 AND partner_id=$2 AND sender_id=$1 LIMIT 1', [userId, partnerId]);
    if (!started.rowCount) { res.status(403).json({ error: 'You can reply once this user messages you' }); return false; }
  } else if (target.kyc !== 'approved') {
    res.status(404).json({ error: 'Not found' });
    return false;
  }

  const client = await pool.connect();
  let msg;
  try {
    await client.query('BEGIN');
    msg = (await client.query(
      `INSERT INTO messages (user_id, partner_id, sender_id, body, kind, audio_file, audio_secs) VALUES ($1,$2,$3,$4,$5,$6,$7)
       RETURNING id, body, created_at, kind, audio_secs`,
      [userId, partnerId, req.auth.id, body, kind, audioFile, audioSecs])).rows[0];
    if (req.auth.role === 'user') {
      const debit = await client.query('UPDATE wallets SET balance = balance - $1, updated_at = now() WHERE account_id=$2 AND balance >= $1', [MESSAGE_COST, req.auth.id]);
      if (!debit.rowCount) { await client.query('ROLLBACK'); res.status(402).json({ error: 'Not enough coins. Add coins to keep chatting.' }); return false; }
      const share = Math.min(HOST_EARN, MESSAGE_COST);
      await client.query(`INSERT INTO ledger (account_id, type, amount, ref, idem_key) VALUES ($1,'chat_debit',$2,$3,$4)`,
        [req.auth.id, -MESSAGE_COST, `msg:${msg.id}`, `chat:${msg.id}:debit`]);
      await client.query(`INSERT INTO ledger (account_id, type, amount, ref, idem_key) VALUES ($1,'chat_earning',$2,$3,$4)`,
        [partnerId, share, `msg:${msg.id}`, `chat:${msg.id}:earn`]);
      await client.query('UPDATE wallets SET balance = balance + $1, updated_at = now() WHERE account_id=$2', [share, partnerId]);
    }
    await client.query('COMMIT');
  } catch (e) {
    await client.query('ROLLBACK').catch(() => {});
    throw e;
  } finally {
    client.release();
  }

  const senderName = req.auth.role === 'user' ? (await pool.query('SELECT display_name FROM accounts WHERE id=$1', [req.auth.id])).rows[0].display_name : target.display_name;
  push.notifyMessage(target.id, req.auth.role === 'user' ? senderName : (await pool.query('SELECT display_name FROM accounts WHERE id=$1', [req.auth.id])).rows[0].display_name).catch(() => {});
  const balance = req.auth.role === 'user' ? Number((await pool.query('SELECT balance FROM wallets WHERE account_id=$1', [req.auth.id])).rows[0].balance) : null;
  res.json({ id: Number(msg.id), body: msg.body, created_at: msg.created_at, kind: msg.kind, audio_secs: msg.audio_secs, mine: true, tick: 'sent', balance });
  return true;
}

// Report a conversation (messages stay available to admins) and optionally block
router.post('/:otherId/report', requireAuth(['user', 'partner']), async (req, res) => {
  const reason = String(req.body.reason || '').trim().slice(0, 500);
  if (!reason) return res.status(400).json({ error: 'Tell us what happened' });
  await pool.query('INSERT INTO reports (reporter_id, reported_id, reason) VALUES ($1,$2,$3)', [req.auth.id, req.params.otherId, `[chat] ${reason}`]);
  res.json({ ok: true });
});

router.post('/:otherId/block', requireAuth(['user', 'partner']), async (req, res) => {
  if (req.params.otherId === req.auth.id) return res.status(400).json({ error: 'invalid' });
  // The reason is kept on the block itself, so the admin panel always has it even if the report above failed.
  const reason = String(req.body.reason || '').trim().slice(0, 300) || null;
  await pool.query(
    `INSERT INTO blocks (blocker_id, blocked_id, reason) VALUES ($1,$2,$3)
     ON CONFLICT (blocker_id, blocked_id) DO UPDATE SET reason = COALESCE(EXCLUDED.reason, blocks.reason)`,
    [req.auth.id, req.params.otherId, reason]);
  res.json({ ok: true });
});

// ---- admin (mounted at /admin/chat-voice): voice messages between two people, to check a report
const admin = express.Router();
admin.use(requireAuth(['admin']));
admin.get('/', async (req, res) => {
  const { a, b } = req.query;
  if (![a, b].every((x) => /^[0-9a-f-]{36}$/i.test(String(x || '')))) return res.status(400).json({ error: 'a and b are account ids' });
  const { rows } = await pool.query(
    `SELECT m.id, m.audio_secs, m.created_at, s.display_name AS sender
       FROM messages m JOIN accounts s ON s.id = m.sender_id
      WHERE m.kind='voice' AND ((m.user_id=$1 AND m.partner_id=$2) OR (m.user_id=$2 AND m.partner_id=$1))
      ORDER BY m.id DESC LIMIT 50`, [a, b]);
  res.json(rows);
});
admin.get('/:id/audio', async (req, res) => {
  const row = (await pool.query(`SELECT audio_file FROM messages WHERE id=$1 AND kind='voice'`, [parseInt(req.params.id, 10) || 0])).rows[0];
  if (!row?.audio_file) return res.status(404).json({ error: 'not found' });
  res.sendFile(path.join(VOICE_DIR, path.basename(row.audio_file)),
    { headers: { 'Content-Type': 'audio/mp4', 'Cache-Control': 'no-store', 'X-Content-Type-Options': 'nosniff' } },
    (err) => { if (err && !res.headersSent) res.status(404).json({ error: 'not found' }); });
});

module.exports = { router, admin, MESSAGE_COST, VOICE_DIR };
