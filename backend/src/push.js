const path = require('path');
const admin = require('firebase-admin');
const { pool } = require('./db');
const apns = require('./apns');

let enabled = false;
try {
  const file = process.env.FIREBASE_SERVICE_ACCOUNT;
  const b64 = process.env.FIREBASE_SERVICE_ACCOUNT_B64; // the whole key file, base64 encoded, on one line
  if (b64) {
    const key = JSON.parse(Buffer.from(b64.trim(), 'base64').toString('utf8'));
    admin.initializeApp({ credential: admin.credential.cert(key) });
    enabled = true;
    console.log('[push] Firebase ready for project', key.project_id);
  } else if (file) {
    admin.initializeApp({ credential: admin.credential.cert(require(path.resolve(file))) });
    enabled = true;
  } else {
    console.warn('[push] FIREBASE_SERVICE_ACCOUNT(_B64) not set: push notifications disabled');
  }
} catch (e) {
  console.error('[push] init failed:', e.message);
}

const DEAD_TOKEN_CODES = ['messaging/registration-token-not-registered', 'messaging/invalid-registration-token'];

async function sendFcm(device, message) {
  try {
    await admin.messaging().send({ token: device.push_token, ...message });
  } catch (e) {
    if (DEAD_TOKEN_CODES.includes(e.code)) await pool.query('DELETE FROM devices WHERE push_token=$1', [device.push_token]);
    else console.error('[push] send failed:', e.code || e.message);
  }
}

const devicesOf = async (accountId) =>
  (await pool.query('SELECT push_token, platform, voip_token FROM devices WHERE account_id=$1', [accountId])).rows;

// Ring the partner. Android: data-only high-priority FCM (the app builds the native call screen).
// iOS with a VoIP token: APNs VoIP push (full-screen CallKit ring). Otherwise: a visible time-sensitive notification.
async function notifyIncomingCall(partnerId, callId, callerName) {
  const expiry = String(Math.floor(Date.now() / 1000) + 20);
  await Promise.all((await devicesOf(partnerId)).map(async (d) => {
    if (d.platform === 'ios' && d.voip_token && apns.enabled) {
      try {
        await apns.sendVoip(d.voip_token, { id: callId, nameCaller: callerName, handle: 'Voice call', isVideo: false });
        return; // VoIP push delivered: do not also send an FCM alert (it would ring twice)
      } catch (e) {
        if (apns.isDeadToken(e)) await pool.query('UPDATE devices SET voip_token=NULL WHERE voip_token=$1', [d.voip_token]);
        else console.error('[apns] send failed:', e.message);
      }
    }
    if (!enabled) return;
    await sendFcm(d, {
      data: { type: 'incoming_call', callId, callerName },
      android: { priority: 'high', ttl: 20000 },
      apns: {
        headers: { 'apns-priority': '10', 'apns-push-type': 'alert', 'apns-expiration': expiry },
        payload: { aps: { alert: { title: 'Incoming call', body: `${callerName} wants to talk` }, sound: 'default', 'interruption-level': 'time-sensitive' } },
      },
    });
  }));
}

// Stop ringing: caller hung up, the call timed out, or another device answered.
async function notifyCallCancelled(partnerId, callId) {
  if (!enabled) return;
  await Promise.all((await devicesOf(partnerId)).map((d) => sendFcm(d, {
    data: { type: 'call_cancelled', callId },
    android: { priority: 'high', ttl: 20000 },
    apns: { headers: { 'apns-priority': '5', 'apns-push-type': 'background' }, payload: { aps: { 'content-available': 1 } } },
  })));
}

// New chat message: a plain notification (never includes the message text)
async function notifyMessage(accountId, fromName) {
  if (!enabled) return;
  await Promise.all((await devicesOf(accountId)).map((d) => sendFcm(d, {
    notification: { title: 'New message', body: `${fromName} sent you a message` },
    data: { type: 'chat_message' },
    android: { priority: 'high' },
  })));
}

// A user sent a gift: a plain notification
async function notifyGift(accountId, fromName, giftLabel) {
  if (!enabled) return;
  await Promise.all((await devicesOf(accountId)).map((d) => sendFcm(d, {
    notification: { title: 'You got a gift 🎁', body: `${fromName} sent you ${giftLabel}` },
    data: { type: 'chat_message' },
    android: { priority: 'high' },
  })));
}

// A host tapped "Ping" in a chat: tell that one user she is online ("Hita is online. Call now!").
async function notifyPing(accountId, hostFirst, hostId) {
  if (!enabled) return;
  await Promise.all((await devicesOf(accountId)).map((d) => sendFcm(d, {
    notification: { title: `${hostFirst} is online. Call now!`, body: 'Tap to open Talkory and call her.' },
    data: { type: 'host_ping', hostId: String(hostId) },
    android: { priority: 'high', ttl: 30 * 60 * 1000 }, // stale after 30 minutes: she may be offline by then
  })));
}

// The Talkory team is video calling this person from the admin panel. A plain notification; tapping it opens the app, which then rings.
async function notifyAdminVideoCall(accountId) {
  if (!enabled) return;
  await Promise.all((await devicesOf(accountId)).map((d) => sendFcm(d, {
    notification: { title: 'Talkory is calling you', body: 'Open the app to answer the video call' },
    data: { type: 'admin_video_call' },
    android: { priority: 'high', ttl: 40000 },
  })));
}

// "Best friends" of a host: users who have talked with them BEST_FRIEND_MINUTES (45) minutes in total (same rule as the badge in chat.js)
const BEST_FRIEND_SECONDS = Number(process.env.BEST_FRIEND_MINUTES || 45) * 60;
const bestFriendIds = async (hostId) => (await pool.query(
  `SELECT user_id FROM calls WHERE partner_id=$1 AND started_at IS NOT NULL GROUP BY user_id HAVING SUM(billed_seconds) >= $2`,
  [hostId, BEST_FRIEND_SECONDS])).rows.map((r) => r.user_id);

async function sendToTokens(tokens, message, label) {
  for (let i = 0; i < tokens.length; i += 500) {
    const chunk = tokens.slice(i, i + 500);
    try {
      const res = await admin.messaging().sendEachForMulticast({ tokens: chunk, ...message });
      const dead = [];
      res.responses.forEach((r, k) => { if (!r.success && DEAD_TOKEN_CODES.includes(r.error?.code)) dead.push(chunk[k]); });
      if (dead.length) await pool.query('DELETE FROM devices WHERE push_token = ANY($1)', [dead]);
    } catch (e) {
      console.error(`[push] ${label} send failed:`, e.code || e.message);
    }
  }
}

// Users who tapped the heart on this host
const favouriteIds = async (hostId) => (await pool.query('SELECT user_id FROM favourite_hosts WHERE host_id=$1', [hostId])).rows.map((r) => r.user_id);

// A host just went online: tell their best friends ("Your best friend <name> is online!!") and the users who made them a favourite
async function notifyBestFriendsOnline(hostId, hostName) {
  if (!enabled) return;
  const friends = await bestFriendIds(hostId);
  const favs = (await favouriteIds(hostId)).filter((id) => !friends.includes(id)); // best friends get only their own alert
  const first = String(hostName || 'Your friend').split(/\s+/)[0].slice(0, 30);
  const send = async (ids, title, label) => {
    if (!ids.length) return;
    const { rows } = await pool.query('SELECT DISTINCT push_token FROM devices WHERE account_id = ANY($1)', [ids]);
    await sendToTokens(rows.map((r) => r.push_token), {
      notification: { title }, // one line only: no body text
      data: { type: 'best_friend_online', hostId: String(hostId) },
      android: { priority: 'high', ttl: 60 * 60 * 1000 },
    }, label);
  };
  await send(friends, `Your best friend ${first} is online!!`, 'best-friend-online');
  await send(favs, `❤️ Your favourite ${first} is online now!`, 'favourite-online');
}

// A host just went online: tell every user's phone. Plain notification, no call data. (Best friends get their own, nicer alert instead.)
async function notifyHostOnline(hostId, hostName) {
  if (!enabled) return;
  const first = String(hostName || 'A host').split(/\s+/)[0].slice(0, 30);
  const friends = [...await bestFriendIds(hostId), ...await favouriteIds(hostId)]; // they already got the personal alert
  const { rows } = await pool.query(
    `SELECT DISTINCT d.push_token FROM devices d JOIN accounts a ON a.id=d.account_id
      WHERE a.role='user' AND a.id<>$1 AND NOT (a.id = ANY($2::uuid[])) LIMIT 20000`, [hostId, friends]);
  const tokens = rows.map((r) => r.push_token);
  for (let i = 0; i < tokens.length; i += 500) {
    const chunk = tokens.slice(i, i + 500);
    try {
      const res = await admin.messaging().sendEachForMulticast({
        tokens: chunk,
        notification: { title: `${first} is online now`, body: 'Say hello! Tap to open Talkory.' },
        data: { type: 'host_online', hostId: String(hostId) },
        android: { priority: 'normal', ttl: 60 * 60 * 1000 },
      });
      const dead = [];
      res.responses.forEach((r, k) => { if (!r.success && DEAD_TOKEN_CODES.includes(r.error?.code)) dead.push(chunk[k]); });
      if (dead.length) await pool.query('DELETE FROM devices WHERE push_token = ANY($1)', [dead]);
    } catch (e) {
      console.error('[push] host-online send failed:', e.code || e.message);
    }
  }
}

// An admin arranged a meeting (or started one). A plain notification to everyone invited; tapping it opens the app, which then offers to join.
async function notifyMeeting(accountIds, { title, body }) {
  if (!enabled || !accountIds.length) return;
  const tokens = [];
  for (let i = 0; i < accountIds.length; i += 5000) {
    const { rows } = await pool.query('SELECT DISTINCT push_token FROM devices WHERE account_id = ANY($1)', [accountIds.slice(i, i + 5000)]);
    tokens.push(...rows.map((r) => r.push_token));
  }
  for (let i = 0; i < tokens.length; i += 500) {
    const chunk = tokens.slice(i, i + 500);
    try {
      const res = await admin.messaging().sendEachForMulticast({
        tokens: chunk,
        notification: { title, body },
        data: { type: 'meeting' },
        android: { priority: 'high', ttl: 60 * 60 * 1000 },
      });
      const dead = [];
      res.responses.forEach((r, k) => { if (!r.success && DEAD_TOKEN_CODES.includes(r.error?.code)) dead.push(chunk[k]); });
      if (dead.length) await pool.query('DELETE FROM devices WHERE push_token = ANY($1)', [dead]);
    } catch (e) {
      console.error('[push] meeting send failed:', e.code || e.message);
    }
  }
}

// Book-next-slot: the host is free now and kept for this user for a short time
async function notifySlotReady(userId, hostId, hostName, holdSeconds) {
  if (!enabled) return;
  const first = String(hostName || 'Your host').split(/\s+/)[0].slice(0, 30);
  const { rows } = await pool.query('SELECT DISTINCT push_token FROM devices WHERE account_id=$1', [userId]);
  await sendToTokens(rows.map((r) => r.push_token), {
    notification: { title: `⏰ ${first} is free now!`, body: `Your booked slot: call within ${Math.round(holdSeconds / 60)} minutes or the next person gets the turn.` },
    data: { type: 'slot_ready', hostId: String(hostId) },
    android: { priority: 'high', ttl: holdSeconds * 1000 },
  }, 'slot-ready');
}

// A short note to one host (weekly bonus and similar)
async function notifyHostNote(hostId, title, body) {
  if (!enabled) return;
  const { rows } = await pool.query('SELECT DISTINCT push_token FROM devices WHERE account_id=$1', [hostId]);
  await sendToTokens(rows.map((r) => r.push_token), { notification: { title, body }, data: { type: 'host_note' }, android: { priority: 'normal' } }, 'host-note');
}

// Peak hours: many users are online, few hosts. Sent to offline hosts.
async function notifyHostsPeak(hostIds, usersOnline) {
  if (!enabled || !hostIds.length) return;
  const { rows } = await pool.query('SELECT DISTINCT push_token FROM devices WHERE account_id = ANY($1)', [hostIds]);
  await sendToTokens(rows.map((r) => r.push_token), {
    notification: { title: '📞 Lots of users online now!', body: `${usersOnline} people are looking for someone to talk to. Go online to get calls.` },
    data: { type: 'peak_hours' },
    android: { priority: 'high', ttl: 30 * 60 * 1000 },
  }, 'peak-hours');
}

module.exports = { notifyHostNote, notifyHostsPeak, notifySlotReady, notifyIncomingCall, notifyCallCancelled, notifyMessage, notifyGift, notifyHostOnline, notifyBestFriendsOnline, notifyAdminVideoCall, notifyMeeting, notifyPing };
