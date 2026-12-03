const crypto = require('crypto');
const router = require('express').Router();
const { RtcTokenBuilder, RtcRole } = require('agora-token');
const { pool, redis, requireAuth } = require('./db');
const { billTick, TICK_SECONDS, rateFor, isVip } = require('./billing');
const push = require('./push');
const { finishCall } = require('./callctl');
const { ringTimeout, scheduleTick } = require('./queue');
const { freeSecondsFor } = require('./freecall');
const { claimHost } = require('./randomcall');

const CALL_MAX_SECONDS = 4 * 3600; // token + privilege lifetime, also the partner busy-lock lifetime
// A random call rings for less time than one where the user chose the host: there are others waiting.
const RANDOM_RING_MS = Number(process.env.RANDOM_RING_SECONDS || 15) * 1000;
const agoraToken = (channel, uid) =>
  RtcTokenBuilder.buildTokenWithUid(
    process.env.AGORA_APP_ID, process.env.AGORA_APP_CERT, channel, uid, RtcRole.PUBLISHER,
    CALL_MAX_SECONDS, CALL_MAX_SECONDS); // both are durations in seconds

// User starts a call
router.post('/', requireAuth(['user']), async (req, res) => {
  const { partnerId } = req.body;
  const { rows } = await pool.query(
    `SELECT p.rate_per_min, p.is_online, p.manual_busy FROM partner_profiles p
      JOIN accounts a ON a.id=p.account_id
      WHERE p.account_id=$1 AND p.kyc='approved' AND NOT a.is_blocked`, [partnerId]);
  const p = rows[0];
  if (!p || !p.is_online) return res.status(409).json({ error: 'partner offline' });
  if (p.manual_busy) return res.status(409).json({ error: 'partner is busy right now' });

  const blocked = await pool.query(
    'SELECT 1 FROM blocks WHERE (blocker_id=$1 AND blocked_id=$2) OR (blocker_id=$2 AND blocked_id=$1)',
    [req.auth.id, partnerId]);
  if (blocked.rowCount) return res.status(403).json({ error: 'this host is unavailable' });

  const vip = await isVip(req.auth.id);
  const callRate = rateFor({ is_vip: vip }); // fixed price per minute (cheaper for VIP), see billing.js
  const minCost = Math.ceil((callRate * Number(process.env.MIN_CALL_SECONDS || 60)) / 60);
  const free = false; // the free 2-minute call is offered by hosts (see hostcalls.js), not on calls a user starts
  const w = await pool.query('SELECT balance FROM wallets WHERE account_id=$1', [req.auth.id]);
  if (!free && Number(w.rows[0].balance) < minCost) return res.status(402).json({ error: 'insufficient balance', required: minCost });

  if (!(await require('./slots').canCall(partnerId, req.auth.id)))
    return res.status(409).json({ error: 'This host is kept for a user who booked a slot. Tap "Book next" to get in line.' });

  // Atomic busy lock: only one call per partner
  if (!(await redis.set(`partner:busy:${partnerId}`, req.auth.id, 'EX', CALL_MAX_SECONDS, 'NX')))
    return res.status(409).json({ error: 'partner busy' });

  const channel = `call_${crypto.randomBytes(8).toString('hex')}`;
  let call;
  try {
    call = (await pool.query(
      `INSERT INTO calls (user_id, partner_id, channel_name, rate_per_min, is_free, is_vip) VALUES ($1,$2,$3,$4,$5,$6) RETURNING *`,
      [req.auth.id, partnerId, channel, callRate, free, vip])).rows[0];
  } catch (e) {
    await redis.del(`partner:busy:${partnerId}`); // never leave a host busy on a call that was not created
    throw e;
  }

  const caller = await pool.query('SELECT display_name FROM accounts WHERE id=$1', [req.auth.id]);
  push.notifyIncomingCall(partnerId, call.id, (vip ? '👑 VIP · ' : '') + caller.rows[0].display_name).catch(() => {});
  await ringTimeout(call.id);

  res.json({ callId: call.id, appId: process.env.AGORA_APP_ID, channel, token: agoraToken(channel, 1), uid: 1 });
});

// Random Call: the user taps one button and we ring whoever is free.
// The app sends back every host it has already tried, so a no-answer rolls straight on to the next.
// Answers { none: true } when nobody is available, rather than an error, so the app can say so kindly.
router.post('/random', requireAuth(['user']), async (req, res) => {
  const vip = await isVip(req.auth.id);
  const callRate = rateFor({ is_vip: vip });
  const minCost = Math.ceil((callRate * Number(process.env.MIN_CALL_SECONDS || 60)) / 60);
  const w = await pool.query('SELECT balance FROM wallets WHERE account_id=$1', [req.auth.id]);
  if (Number(w.rows[0].balance) < minCost) return res.status(402).json({ error: 'insufficient balance', required: minCost });

  // Holds the busy lock on whichever host it returns, so two users can never land on the same one.
  const host = await claimHost(req.auth.id, req.body.exclude, CALL_MAX_SECONDS);
  if (!host) return res.json({ none: true });

  const channel = `call_${crypto.randomBytes(8).toString('hex')}`;
  let call;
  try {
    call = (await pool.query(
      `INSERT INTO calls (user_id, partner_id, channel_name, rate_per_min, is_free, is_vip, is_random)
       VALUES ($1,$2,$3,$4,false,$5,true) RETURNING *`,
      [req.auth.id, host.id, channel, callRate, vip])).rows[0];
  } catch (e) {
    await redis.del(`partner:busy:${host.id}`); // never strand a host as busy on a call that was not created
    throw e;
  }

  const caller = await pool.query('SELECT display_name FROM accounts WHERE id=$1', [req.auth.id]);
  push.notifyIncomingCall(host.id, call.id, (vip ? '👑 VIP · ' : '') + caller.rows[0].display_name).catch(() => {});
  await ringTimeout(call.id, RANDOM_RING_MS); // shorter ring than a chosen host: the app has others to try

  res.json({
    callId: call.id, appId: process.env.AGORA_APP_ID, channel, token: agoraToken(channel, 1), uid: 1,
    partnerId: host.id, partnerName: host.display_name, avatarUrl: host.avatar_url,
    tagline: host.tagline || '', ringSeconds: Math.round(RANDOM_RING_MS / 1000),
  });
});

// Partner polls for a ringing call (interim until push/WebSocket is added)
router.get('/incoming', requireAuth(['partner']), async (req, res) => {
  const { rows } = await pool.query(
    `SELECT c.id, a.display_name AS user_name FROM calls c JOIN accounts a ON a.id = c.user_id
      WHERE c.partner_id=$1 AND c.status='ringing' AND c.initiated_by='user' ORDER BY c.created_at DESC LIMIT 1`, [req.auth.id]);
  res.json(rows[0] || null);
});

// Partner accepts -> billing starts
router.post('/:id/accept', requireAuth(['partner']), async (req, res) => {
  const { rows } = await pool.query(
    `UPDATE calls SET status='active', started_at=now()
      WHERE id=$1 AND partner_id=$2 AND initiated_by='user' AND status='ringing' RETURNING *`, [req.params.id, req.auth.id]);
  const call = rows[0];
  if (!call) return res.status(409).json({ error: 'call not available' });

  if (!(await billTick(call, 1))) { // first 15s are charged up front
    await finishCall(call.id, 'failed');
    return res.status(402).json({ error: 'caller balance too low' });
  }
  await redis.set(`call:hb:${call.id}`, 1, 'EX', 40);
  await scheduleTick(call.id, 2); // the queue bills every following 15s

  res.json({ callId: call.id, appId: process.env.AGORA_APP_ID, channel: call.channel_name, token: agoraToken(call.channel_name, 2), uid: 2 });
});

router.post('/:id/reject', requireAuth(['partner']), async (req, res) => {
  const { rows } = await pool.query('SELECT 1 FROM calls WHERE id=$1 AND partner_id=$2', [req.params.id, req.auth.id]);
  if (!rows[0]) return res.status(404).json({ error: 'not found' });
  await finishCall(req.params.id, 'rejected', ['ringing']);
  res.json({ ok: true });
});

// Either side ends the call
router.post('/:id/end', requireAuth(['user', 'partner']), async (req, res) => {
  const { rows } = await pool.query(
    'SELECT 1 FROM calls WHERE id=$1 AND (user_id=$2 OR partner_id=$2)', [req.params.id, req.auth.id]);
  if (!rows[0]) return res.status(404).json({ error: 'not found' });
  const call = await finishCall(req.params.id, 'ended');
  res.json({ ok: true, billedSeconds: call?.billed_seconds ?? 0 });
});

// Polled by the call screens: is the call still live, and how long can the user keep talking?
// secondsLeft is counted in whole billing ticks, so it matches when the server will actually cut the call.
router.get('/:id/status', requireAuth(['user', 'partner']), async (req, res) => {
  const c = await callFor(req, res); if (!c) return;
  let secondsLeft = null;
  if (c.status === 'active') {
    await redis.set(`call:hb:${c.id}`, 1, 'EX', 40);
    await redis.set(`call:hb:${c.id}:${req.auth.id}`, Date.now(), 'EX', 300); // per side, so each phone can tell whether the other app is still alive
  }
  if (c.status === 'active' && c.is_free) secondsLeft = Math.max(0, freeSecondsFor(c) - c.billed_seconds); // both sides see the free time left
  else if (c.status === 'active') { // the user's balance decides when the call ends: the host sees the same countdown
    const w = await pool.query('SELECT balance FROM wallets WHERE account_id=$1', [c.user_id]);
    const tickCost = Math.ceil((rateFor(c) * TICK_SECONDS) / 60);
    secondsLeft = Math.floor(Number(w.rows[0].balance) / tickCost) * TICK_SECONDS;
  }
  // Seconds since the other phone last checked in. The app waits through a short network blip,
  // but stops waiting once this shows the other app is really gone. null = not seen yet.
  let peerSeen = null;
  if (c.status === 'active') {
    const at = await redis.get(`call:hb:${c.id}:${req.auth.id === c.user_id ? c.partner_id : c.user_id}`);
    if (at) peerSeen = Math.max(0, Math.round((Date.now() - Number(at)) / 1000));
  }
  res.json({ status: c.status, secondsLeft, free: !!c.is_free, isHost: req.auth.id !== c.user_id, peerSeen });
});

// ---- post-call: rating, report, block (either side may report/block; only the user rates)
const otherParty = (c, me) => (c.user_id === me ? c.partner_id : c.user_id);
async function callFor(req, res) {
  const { rows } = await pool.query(
    'SELECT * FROM calls WHERE id=$1 AND (user_id=$2 OR partner_id=$2)', [req.params.id, req.auth.id]);
  if (!rows[0]) res.status(404).json({ error: 'not found' });
  return rows[0];
}

router.post('/:id/rate', requireAuth(['user']), async (req, res) => {
  const stars = Number(req.body.stars);
  if (!Number.isInteger(stars) || stars < 1 || stars > 5) return res.status(400).json({ error: 'stars must be 1-5' });
  const c = await callFor(req, res); if (!c) return;
  if (!c.started_at) return res.status(409).json({ error: 'call did not connect' });
  const comment = String(req.body.comment || '').trim().slice(0, 500) || null;
  const ins = await pool.query(
    'INSERT INTO ratings (call_id, user_id, partner_id, stars, comment) VALUES ($1,$2,$3,$4,$5) ON CONFLICT (call_id) DO NOTHING',
    [c.id, c.user_id, c.partner_id, stars, comment]);
  if (ins.rowCount)
    await pool.query(
      'UPDATE partner_profiles SET rating_avg=(rating_avg*rating_count+$1)/(rating_count+1), rating_count=rating_count+1 WHERE account_id=$2',
      [stars, c.partner_id]);
  res.json({ ok: true });
});

router.post('/:id/report', requireAuth(['user', 'partner']), async (req, res) => {
  const reason = String(req.body.reason || '').trim().slice(0, 500);
  if (reason.length < 3) return res.status(400).json({ error: 'please choose a reason' });
  const c = await callFor(req, res); if (!c) return;
  const dup = await pool.query('SELECT 1 FROM reports WHERE call_id=$1 AND reporter_id=$2', [c.id, req.auth.id]);
  if (!dup.rowCount)
    await pool.query('INSERT INTO reports (reporter_id, reported_id, call_id, reason) VALUES ($1,$2,$3,$4)',
      [req.auth.id, otherParty(c, req.auth.id), c.id, reason]);
  res.json({ ok: true });
});

router.post('/:id/block', requireAuth(['user', 'partner']), async (req, res) => {
  const c = await callFor(req, res); if (!c) return;
  // The reason is kept on the block itself, so the admin panel always has it even if the report above failed.
  const reason = String(req.body.reason || '').trim().slice(0, 300) || null;
  await pool.query(
    `INSERT INTO blocks (blocker_id, blocked_id, reason) VALUES ($1,$2,$3)
     ON CONFLICT (blocker_id, blocked_id) DO UPDATE SET reason = COALESCE(EXCLUDED.reason, blocks.reason)`,
    [req.auth.id, otherParty(c, req.auth.id), reason]);
  res.json({ ok: true });
});

module.exports = router;
