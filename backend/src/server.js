require('dotenv').config();
const Sentry = require('@sentry/node');
if (process.env.SENTRY_DSN) Sentry.init({ dsn: process.env.SENTRY_DSN, sendDefaultPii: false, tracesSampleRate: 0, environment: process.env.NODE_ENV });
require('express-async-errors'); // errors thrown in async routes reach the error handler instead of crashing the process
const express = require('express');
const rateLimit = require('express-rate-limit');
const jwt = require('jsonwebtoken');
const path = require('path');
const wallet = require('./wallet');
const { pool, redis } = require('./db');
const { startWorker } = require('./queue');
const bootstrap = require('./bootstrap');

const app = express();
app.set('trust proxy', 1); // behind Caddy: use the real client IP
app.disable('x-powered-by'); // don't tell visitors which server software runs here
// Security headers on every answer: no sniffing file types, no showing the API or admin panel inside other sites' frames,
// https only, and no location for pages served from here (the apps are not affected).
app.use((req, res, next) => {
  res.set({
    'X-Content-Type-Options': 'nosniff',
    'X-Frame-Options': 'DENY',
    'Content-Security-Policy': "frame-ancestors 'none'; base-uri 'self'; object-src 'none'",
    'Referrer-Policy': 'strict-origin-when-cross-origin',
    'Strict-Transport-Security': 'max-age=31536000; includeSubDomains',
    'Permissions-Policy': 'camera=(self), microphone=(self), geolocation=()', // the admin panel's video calls use camera and mic
  });
  next();
});

// Must come BEFORE express.json() and the rate limiter: webhook signature is computed over the raw body
app.post('/webhooks/razorpay', express.raw({ type: 'application/json' }), wallet.webhook);
app.post('/webhooks/razorpayx', express.raw({ type: 'application/json' }), require('./autopayout').webhook);

// Phones on one mobile carrier often share a single IP, so the general limit is generous.
const limit = (windowMs, max, keyGenerator) => rateLimit({ windowMs, limit: max, standardHeaders: true, legacyHeaders: false, message: { error: 'Too many requests. Please slow down.' },
  ...(keyGenerator ? { keyGenerator, validate: false } : {}) });
// Logged-in phones are counted one by one, so many on the same Wi-Fi or carrier address don't block each other.
// The token is verified first: a made-up one is counted by address like any stranger.
const caller = (req) => {
  try {
    return `acc:${jwt.verify((req.headers.authorization || '').replace('Bearer ', ''), process.env.JWT_SECRET, { algorithms: ['HS256'] }).id}`;
  } catch {
    return req.ip;
  }
};
app.get('/health', (_, res) => res.json({ ok: true }));
app.use(limit(60 * 1000, 600, caller));
app.use('/auth/request-otp', limit(10 * 60 * 1000, 20)); // protects your SMS bill (there is also a 30s cooldown per phone)
app.use('/auth/verify-otp', limit(10 * 60 * 1000, 60));

app.use('/partner/kyc', express.json({ limit: '6mb' })); // base64 photos
app.use('/partner/avatar', express.json({ limit: '3mb' }));
app.use('/account/avatar', express.json({ limit: '3mb' }));
app.use('/partner/intro', express.json({ limit: '1.5mb' })); // base64 audio
app.use('/account/agreement', express.json({ limit: '400kb' })); // signature image
app.use(/^\/chat\/[^/]+\/voice$/, express.json({ limit: '1mb' })); // base64 voice messages (30 s)
app.use(express.json());
app.use('/auth', require('./auth'));
app.use('/partners', require('./partners'));
app.use('/calls', require('./calls'));
app.use('/host-calls', require('./hostcalls'));
app.use('/wallet', wallet.router);
app.use('/checkin', require('./checkin')); // daily check-in coins and streak
app.use('/referrals', require('./referrals').router); // refer and earn
app.use('/admin/referrals', require('./referrals').admin);
app.use('/admin/missed-fines', require('./missedcalls').admin); // hosts fined for ignoring calls
app.use('/reports', require('./reports').router); // call-quality and crash reports from the apps
app.use('/admin/health', require('./reports').admin);
app.get('/legal/support', (req, res) => res.type('html').send(require('./support')(process.env.SUPPORT_EMAIL)));
app.use('/legal', express.static(path.join(__dirname, '../legal'), { extensions: ['html'] })); // /legal/terms, /legal/privacy
app.use('/account', require('./account').router);
const avatars = require('./avatars');
app.use('/avatars', express.static(avatars.PUBLIC, { maxAge: '30d', immutable: true, index: false })); // approved photos only
app.use('/account/avatar', avatars.userRouter);
app.use('/account/agreement', require('./useragreement').router);
const intros = require('./intros');
app.use('/intros', express.static(intros.PUBLIC, { maxAge: '30d', immutable: true, index: false })); // approved voice intros only
app.use('/partner/intro', intros.router);
app.use('/admin/intros', intros.admin);
app.use('/admin/avatars', require('./aicheck').adminAvatars); // list with AI score, before the rest of the photo review routes
app.use('/admin/avatars', avatars.admin);
app.use('/admin/contracts', require('./contract').admin);
app.use('/admin/inactive-hosts', require('./cleanup').admin); // hosts away for a long time: who will be deleted, who is waiting for a withdrawal
app.use('/admin/host-records', require('./hostfiles').admin); // KYC photos, profile photos and agreements saved in the database
app.use('/admin/agreements', require('./useragreement').admin);
const tickets = require('./tickets');
app.use('/admin/tickets', tickets.admin);
const adminCalls = require('./admincalls');
app.use('/admin/video-calls', adminCalls.admin);
const meetings = require('./meetings');
app.use('/admin/meetings', meetings.admin);
app.use('/meetings', meetings.app);
app.use('/admin-calls', adminCalls.app);
app.use('/admin/invoices', require('./invoice').admin);
app.use('/invoices', require('./invoice').router); // PDF links and invoice links for the apps
app.use('/admin/me', require('./owner').me);
app.use('/admin/admins', require('./owner').router); // owner only: who is an admin
app.use('/admin', require('./admin'));
app.use('/panel', express.static(path.join(__dirname, '../admin'))); // admin web panel
app.use('/chat', require('./chat').router);
app.use('/admin/chat-voice', require('./chat').admin); // admins play voice messages from a reported chat
app.use('/gifts', require('./gifts').router);
app.use('/support-tickets', tickets.router);
app.use('/devices', require('./devices'));
app.use('/partner/kyc', require('./kyc').router);
app.use('/partner/contract', require('./contract').router);
app.use('/partner/avatar', avatars.router);
app.use('/partner', require('./payouts')); // earnings, payouts, admin payout actions

if (process.env.SENTRY_DSN) Sentry.setupExpressErrorHandler(app);
app.use((err, req, res, next) => {
  console.error(err);
  res.status(500).json({ error: 'server error' });
});

process.on('unhandledRejection', (e) => { console.error('unhandledRejection', e); Sentry.captureException(e); });
process.on('uncaughtException', (e) => { // state may be corrupt: report, then let Docker restart us
  console.error('uncaughtException', e);
  Sentry.captureException(e);
  Sentry.close(2000).finally(() => process.exit(1));
});

async function start() {
  await bootstrap(); // creates tables on a brand-new database
  // Rebuild the "blocked" set from the database. Calls in progress are NOT touched: their timers live in Redis now.
  const blocked = await pool.query('SELECT id FROM accounts WHERE is_blocked');
  await redis.del('blocked');
  if (blocked.rowCount) await redis.sadd('blocked', ...blocked.rows.map((r) => r.id));

  const worker = startWorker();
  const server = app.listen(process.env.PORT || 3000, () => console.log('Talkory backend running'));
  process.on('SIGTERM', async () => { // docker stop / deploy: finish the job in hand, then exit
    server.close();
    await worker.close();
    process.exit(0);
  });
}
start().catch((e) => { console.error('startup failed', e); process.exit(1); });
