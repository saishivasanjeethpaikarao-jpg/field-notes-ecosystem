import {notesRoute,notesCoordinator} from './notes_draft.js';
import {Buffer} from 'node:buffer';
import {geminiCoordinator,geminiRoute} from './gemini_routes.js';
import {dragonflyCoordinator,dragonflyRoute} from './dragonfly_routes.js';
// Field Notes private transcription service (Cloudflare Worker).
//
// What this does: accepts one audio recording per POST from the Field Notes
// app, transcribes it, and returns text plus a short summary. All processing
// runs on Cloudflare Workers AI infrastructure:
// - Transcription + speaker labels: Workers AI @cf/deepgram/nova-3 with
//   diarize=true (hosted by Cloudflare; the diarize/detect_language params
//   come from Cloudflare's model docs and are NOT yet verified live).
//   Falls back to @cf/openai/whisper-large-v3-turbo (no speaker labels).
// - Summary: Workers AI text model turns the transcript into 1-2 useful
//   lines (what was seen, what needs doing) - the full transcript is always
//   kept verbatim alongside it.
//
// Security and cost model:
// - Per-user bearer tokens (secret API_TOKENS, comma-separated). No token,
//   no service. Tokens are issued by the family, never embedded in the app.
// - Server-side rate limit per token (RATE_LIMITER binding) plus hard DAILY
//   PER-TOKEN budgets (requests and audio-seconds) inside a Durable Object.
//   A DO processes one request at a time per user, so budget checks and
//   increments are atomic - concurrent requests cannot slip past the cap
//   the way a KV read-modify-write can (KV is eventually consistent and not
//   atomic; Cloudflare's docs point to Durable Objects for this).
// - Durable idempotency: the app sends X-Note-Id; the result is stored in
//   the same DO for 24h. A retry of the same note returns the stored result
//   instead of re-billing the model; a concurrent duplicate gets 202 and
//   waits. Residual duplicate-bill window: a Worker crash AFTER the AI call
//   but BEFORE the result write can reprocess once (the in-flight marker
//   expires after 10 minutes) - bounded by the daily budgets above.
// - Daily audio-seconds budgets (per token AND account-wide) bound neuron
//   cost, which scales with audio minutes (nova-3: 472.73 neurons/min HTTP
//   per Cloudflare pricing; free allocation 10,000 neurons/day). Duration
//   is derived SERVER-SIDE, never trusted from the client: WAV recordings
//   (what the app produces) are parsed from the RIFF header for the exact
//   duration; any other format (imported m4a) is accounted at a
//   conservative 32 kbps assumption clamped to the per-recording cap -
//   decoding compressed audio in a Worker is out of scope, so that path can
//   still undercount an exotic low-bitrate file, and the real no-charge
//   guard is the account-level one below, not these budgets.
// - The account-wide budget (GLOBAL_DAILY_AUDIO_SECONDS) plus the Workers
//   Free plan's own behavior - exceeding free quotas FAILS instead of
//   billing, per Cloudflare docs - is what actually guarantees no charges.
//   Per-token budgets are fairness, not the no-charge proof. Deploy step 1
//   verifies the account plan before the first live call.
// - 25 MB stays as a hard byte cap
//   enforced by a BOUNDED STREAM READ (missing/lying/chunked Content-Length
//   cannot exhaust Worker memory).
// - On the Workers Free plan, exceeding Cloudflare's own free quotas fails
//   with an error instead of billing (per Cloudflare docs) - the deploy
//   checklist still verifies the account plan before the first live call.
// - Summary input is bounded (SUMMARY_INPUT_CHARS) so a long transcript
//   cannot blow up LLM tokens.
// - Audio is processed in memory and never stored by this Worker. Processing
//   runs on Cloudflare Workers AI infrastructure (nova-3 is Deepgram's
//   model, hosted by Cloudflare; no separate vendor account or key).
//   Retention/jurisdiction follow Cloudflare's own terms - not verified
//   beyond their current docs.
// - The finished transcript + summary are kept in the user's Durable Object
//   for 24h (retry window) and then deleted (purge on each request, plus an
//   alarm 24h after the write).

const MAX_AUDIO_BYTES = 25 * 1024 * 1024;
const SUMMARY_INPUT_CHARS = 6000;
const DAILY_LIMIT_PER_TOKEN = 60;
const DAILY_AUDIO_SECONDS = 900; // ~7,090 nova-3 neurons, inside 10k free
// Account-wide: 1,100s nova-3 (~8,666 neurons) + summary ceiling (~11
// neurons x 60 calls, computed from llama-3.2-3b rates: <=1,500 input
// tokens ~= 7 neurons + <=120 output tokens ~= 4) ~= 9,326 < 10,000 free.
const GLOBAL_DAILY_AUDIO_SECONDS = 1100;
const MAX_RECORDING_SECONDS = 1800;
const IDEMPOTENCY_TTL_MS = 24 * 60 * 60 * 1000;
const INFLIGHT_TIMEOUT_MS = 10 * 60 * 1000;
// Enrollment: a one-time code (shown to the family once, through the vault
// copy flow - never in a chat message) exchanges for a per-phone bearer
// token. 30-minute expiry, single use, 5-attempt lockout.
const ENROLL_CODE_TTL_MS = 30 * 60 * 1000;
const ENROLL_MAX_ATTEMPTS = 5;

function dayKey() {
  return new Date().toISOString().slice(0, 10);
}

// One Durable Object per user token: the single-threaded, transactional
// owner of that user's idempotency records and daily budgets. This is what
// makes "check then increment" and "store result exactly once" atomic.
export class JobCoordinator {
  constructor(ctx, env) {
    this.ctx = ctx;
    this.env = env;
  }

  // Deletes finished-result records (transcript + summary) once their 24h
  // retry window has passed. Runs on every begin, on every complete, and
  // from a Durable Object alarm so a quiet account still gets cleaned up.
  async purgeExpired() {
    const st = this.ctx.storage;
    if (!st.list) return;
    const now = Date.now();
    const all = await st.list({ prefix: 'idem:' });
    for (const [k, v] of all) {
      if (v && v.expires <= now) await st.delete(k);
    }
  }

  // Points the single alarm at the earliest remaining expiry (never later
  // than an earlier record needs). With no records left, clears it.
  async scheduleNextPurge() {
    const st = this.ctx.storage;
    if (!st.list || !st.setAlarm) return;
    const all = await st.list({ prefix: 'idem:' });
    let next = Infinity;
    for (const [, v] of all) {
      if (v && typeof v.expires === 'number' && v.expires < next) next = v.expires;
    }
    if (next === Infinity) {
      if (st.deleteAlarm) await st.deleteAlarm();
      return;
    }
    await st.setAlarm(Math.max(next, Date.now()) + 60 * 1000);
  }

  async alarm() {
    await this.purgeExpired();
    await this.scheduleNextPurge();
  }

  async fetch(request) {
    const url = new URL(request.url);
    if(url.pathname==='/gemini-encode'){
      const encode=async()=>{
        const {bytes,tooLarge}=await readBoundedBody(request,9600044);
        if(tooLarge||!bytes.length)return new Response('invalid',{status:400});
        const digest=Buffer.from(await crypto.subtle.digest('SHA-256',bytes)).toString('hex');
        const encoded=Buffer.from(bytes.buffer,bytes.byteOffset,bytes.byteLength).toString('base64');
        return new Response(encoded,{headers:{'X-Chunk-SHA256':digest}});
      };
      return this.ctx.blockConcurrencyWhile ? this.ctx.blockConcurrencyWhile(encode) : encode();
    }
    const body = await request.json();
    const day = dayKey();
    if (url.pathname.startsWith('/notes-')) {
      const act=()=>notesCoordinator(this.ctx.storage,url.pathname,body,this.env);
      const result=await(this.ctx.blockConcurrencyWhile?this.ctx.blockConcurrencyWhile(act):act());
      if(result){await this.scheduleNextPurge();return Response.json(result);}
    }
    if (url.pathname.startsWith('/dragonfly-')) {
      const act=()=>dragonflyCoordinator(this.ctx.storage,url.pathname,body);
      const result=await (this.ctx.blockConcurrencyWhile?this.ctx.blockConcurrencyWhile(act):act());
      if(result){await this.scheduleNextPurge();return Response.json(result);}
    }
    if (url.pathname.startsWith('/gemini-')) {
      const act=()=>geminiCoordinator(this.ctx.storage,url.pathname,body);
      const result = await (this.ctx.blockConcurrencyWhile ? this.ctx.blockConcurrencyWhile(act) : act());
      if (result) {await this.scheduleNextPurge();return Response.json(result);}
    }
    if (url.pathname === '/begin') {
      await this.purgeExpired();
      await this.scheduleNextPurge();
      const { noteId, audioSeconds } = body;
      if (noteId) {
        const rec = await this.ctx.storage.get(`idem:${noteId}`);
        if (rec && rec.expires > Date.now()) {
          return Response.json({ kind: 'done', payload: rec.payload });
        }
        const inflight = await this.ctx.storage.get(`inflight:${noteId}`);
        if (inflight && Date.now() - inflight < INFLIGHT_TIMEOUT_MS) {
          return Response.json({ kind: 'inflight' });
        }
      }
      const reqs = (await this.ctx.storage.get(`req:${day}`)) || 0;
      if (reqs >= DAILY_LIMIT_PER_TOKEN) {
        return Response.json({ kind: 'daily-limit' });
      }
      const secs = (await this.ctx.storage.get(`secs:${day}`)) || 0;
      if (secs + audioSeconds > DAILY_AUDIO_SECONDS) {
        return Response.json({ kind: 'seconds-limit' });
      }
      const writes = { [`req:${day}`]: reqs + 1 };
      if (noteId) writes[`inflight:${noteId}`] = Date.now();
      await this.ctx.storage.put(writes);
      return Response.json({ kind: 'go' });
    }
    if (url.pathname === '/complete') {
      const writes = {
        [`secs:${day}`]:
          ((await this.ctx.storage.get(`secs:${day}`)) || 0) + body.audioSeconds,
      };
      if (body.noteId) {
        writes[`idem:${body.noteId}`] = {
          payload: body.payload,
          expires: Date.now() + IDEMPOTENCY_TTL_MS,
        };
      }
      await this.ctx.storage.put(writes);
      if (body.noteId) await this.ctx.storage.delete(`inflight:${body.noteId}`);
      if (body.noteId) await this.scheduleNextPurge();
      return Response.json({ ok: true });
    }
    if (url.pathname === '/charge') {
      // Account-wide audio-seconds budget (global instance). Charged BEFORE
      // the AI run; refunded when the model never ran.
      const secs = (await this.ctx.storage.get(`gsecs:${day}`)) || 0;
      if (secs + body.audioSeconds > GLOBAL_DAILY_AUDIO_SECONDS) {
        return Response.json({ kind: 'seconds-limit' });
      }
      await this.ctx.storage.put({ [`gsecs:${day}`]: secs + body.audioSeconds });
      return Response.json({ kind: 'ok' });
    }
    if (url.pathname === '/refund') {
      const secs = (await this.ctx.storage.get(`gsecs:${day}`)) || 0;
      await this.ctx.storage.put({
        [`gsecs:${day}`]: Math.max(0, secs - (body.audioSeconds || 0)),
      });
      return Response.json({ ok: true });
    }
    if (url.pathname === '/fail') {
      // AI errored: release the in-flight marker, refund the request slot,
      // still charge the audio seconds (the model did run).
      const reqs = (await this.ctx.storage.get(`req:${day}`)) || 0;
      const writes = {
        [`req:${day}`]: Math.max(0, reqs - 1),
        [`secs:${day}`]:
          ((await this.ctx.storage.get(`secs:${day}`)) || 0) +
          (body.audioSeconds || 0),
      };
      await this.ctx.storage.put(writes);
      if (body.noteId) await this.ctx.storage.delete(`inflight:${body.noteId}`);
      return Response.json({ ok: true });
    }
    // Device requests reuse the existing account object. Installation secrets are hashed; family email and Google subject are stored for access control.
    if (url.pathname.startsWith('/device-')) {
      const devices = (await this.ctx.storage.get('devices-v1')) || [];
      const now = Date.now();
      const approvedLimit = Math.max(1, Math.min(20, Number(this.env.DEVICE_APPROVAL_LIMIT) || 5));
      const pendingLimit = Math.max(1, Math.min(128, Number(this.env.DEVICE_PENDING_LIMIT) || 32));
      const active = devices.filter(d => d.state === 'approved');
      const pending = devices.filter(d => d.state === 'pending');
      if (url.pathname === '/device-request') {
        const existing = devices.find(d => d.hash === body.hash);
        // A verified identity (checked by the Worker before this call) is
        // approved only when it is on the owner-managed allowlist. Owner
        // rejection or owner revocation of this device is never overridden;
        // a revocation caused by allowlist removal can be undone only by
        // re-adding the member and a fresh verified sign-in.
        let family = null;
        if (body.identity) {
          const allow = (await this.ctx.storage.get('allow-v1')) || [];
          const entry = allow.find(a => (a.sub ? a.sub === body.identity.sub : a.email === body.identity.email));
          if (entry && (!entry.afterSec || body.identity.iat > entry.afterSec)) {
            if (!entry.sub) { entry.sub = body.identity.sub; await this.ctx.storage.put({ 'allow-v1': allow }); }
            family = { sub: body.identity.sub, email: body.identity.email };
          }
        }
        if (existing) {
          // Explicit identity requests must not retain another account's access.
          if (existing.state === 'approved' && body.identityAttempted && (!family || existing.sub !== family.sub)) {
            await this.ctx.storage.delete(`itok:${existing.hash}`);
            existing.state = 'pending'; delete existing.sub; delete existing.email;
            await this.ctx.storage.put({ 'devices-v1': devices });
          }
          const upgradable = existing.state === 'pending' || (existing.state === 'revoked' && ['allowlist', 'signout'].includes(existing.revokedBy));
          if (!family || !upgradable || (existing.afterSec && body.identity.iat <= existing.afterSec)) return Response.json({ status: existing.state, reason: body.identity && !family ? 'not-on-family-list' : undefined });
          if (devices.filter(d => d.state === 'approved').length >= approvedLimit) return Response.json({ status: 'capacity' });
          existing.state = 'approved'; existing.sub = family.sub; existing.email = family.email; delete existing.revokedBy;
          await this.ctx.storage.put({ 'devices-v1': devices, [`itok:${existing.hash}`]: { created: now, label: existing.label, sub: family.sub } });
          return Response.json({ status: 'approved' });
        }
        if (family) {
          if (active.length >= approvedLimit) return Response.json({ status: 'capacity' });
          const rec = { hash: body.hash, label: String(body.label || 'Field Notes phone').slice(0, 60), created: now, state: 'approved', sub: family.sub, email: family.email };
          const terminal = devices.filter(d => d.state === 'revoked' || d.state === 'rejected').slice(-128);
          await this.ctx.storage.put({ 'devices-v1': [...active, ...pending, ...terminal, rec], [`itok:${rec.hash}`]: { created: now, label: rec.label, sub: family.sub } });
          return Response.json({ status: 'approved' });
        }
        if (pending.length >= pendingLimit) return Response.json({ status: 'capacity' });
        const rec = { hash: body.hash, label: String(body.label || 'Field Notes phone').slice(0, 60), created: now, state: 'pending' };
        // Keep bounded terminal history so revoked/rejected phones keep a clear status.
        // Trimming history never restores the independently removed token.
        const terminal = devices.filter(d => d.state === 'revoked' || d.state === 'rejected').slice(-128);
        await this.ctx.storage.put({ 'devices-v1': [...active, ...pending, ...terminal, rec] });
        return Response.json({ status: 'pending', reason: body.identity ? 'not-on-family-list' : undefined });
      }
      if (url.pathname === '/device-disconnect') {
        const rec = devices.find(d => d.hash === body.hash);
        await this.ctx.storage.delete(`itok:${body.hash}`);
        if (rec) { rec.state = 'revoked'; rec.revokedBy = 'signout'; rec.afterSec = Math.floor(now / 1000); await this.ctx.storage.put({ 'devices-v1': devices }); }
        return Response.json({ status: 'revoked' });
      }
      if (url.pathname === '/device-status') {
        const rec = devices.find(d => d.hash === body.hash);
        return Response.json({ status: rec?.state || 'not-requested' });
      }
      if (url.pathname === '/device-list') return Response.json({ devices: devices.map(d => ({ id: d.hash, label: d.label, created: d.created, state: d.state, family: !!d.sub })), approvedLimit, legacyEnrollmentEnabled: this.env.LEGACY_ENROLLMENT_ENABLED === 'true' });
      if (url.pathname === '/device-decide') {
        const rec = devices.find(d => d.hash === body.id);
        if (!rec) return Response.json({ status: 'not-found' });
        if (body.action === 'approve') {
          if (this.env.LEGACY_ENROLLMENT_ENABLED !== 'true') return Response.json({ status: 'family-sign-in-required' });
          if (rec.state !== 'approved' && active.length >= approvedLimit) return Response.json({ status: 'capacity' });
          rec.state = 'approved';
          await this.ctx.storage.put({ [`itok:${rec.hash}`]: { created: now, label: rec.label } });
        } else if (body.action === 'reject' || body.action === 'revoke') {
          rec.state = body.action === 'reject' ? 'rejected' : 'revoked';
          await this.ctx.storage.delete(`itok:${rec.hash}`);
        } else return Response.json({ status: 'invalid' });
        await this.ctx.storage.put({ 'devices-v1': devices });
        return Response.json({ status: rec.state });
      }
    }
    if (url.pathname.startsWith('/allow-')) {
      const allow = (await this.ctx.storage.get('allow-v1')) || [];
      if (url.pathname === '/allow-list') return Response.json({ members: allow.map(a => ({ email: a.email, signedIn: !!a.sub })), limit: MAX_ALLOWLIST });
      if (url.pathname === '/allow-add') {
        if (allow.some(a => a.email === body.email)) return Response.json({ status: 'exists' });
        if (allow.length >= MAX_ALLOWLIST) return Response.json({ status: 'capacity' });
        const removed = await this.ctx.storage.get(`allow-removed:${body.email}`);
        allow.push({ email: body.email, added: Date.now(), ...(removed ? { afterSec: removed } : {}) });
        await this.ctx.storage.put({ 'allow-v1': allow });
        return Response.json({ status: 'added' });
      }
      if (url.pathname === '/allow-remove') {
        const entry = allow.find(a => a.email === body.email);
        if (!entry) return Response.json({ status: 'not-found' });
        await this.ctx.storage.put({ 'allow-v1': allow.filter(a => a !== entry), [`allow-removed:${body.email}`]: Math.floor(Date.now() / 1000) });
        // Revoke every device approved through this identity right now, not
        // only future enrollments. The token record is deleted, so the
        // phone's next transcription call is refused.
        const devs = (await this.ctx.storage.get('devices-v1')) || [];
        let revoked = 0;
        for (const d of devs) {
          if (d.state === 'approved' && d.sub && ((entry.sub && d.sub === entry.sub) || d.email === entry.email)) {
            d.state = 'revoked'; d.revokedBy = 'allowlist'; revoked++;
            await this.ctx.storage.delete(`itok:${d.hash}`);
          }
        }
        await this.ctx.storage.put({ 'devices-v1': devs });
        return Response.json({ status: 'removed', revoked });
      }
      return Response.json({ status: 'invalid' });
    }
    if (url.pathname === '/enroll-new') {
      if (this.env.LEGACY_ENROLLMENT_ENABLED !== 'true') return Response.json({ kind: 'disabled' });
      const code = generateEnrollCode();
      const hash = await sha256Hex(code);
      await this.ctx.storage.put({
        [`ecode:${hash}`]: {
          expires: Date.now() + ENROLL_CODE_TTL_MS,
          attempts: 0,
          used: false,
        },
      });
      // The plaintext code crosses this boundary exactly once, to the
      // admin caller. It is never stored or logged.
      return Response.json({ code, expires: Date.now() + ENROLL_CODE_TTL_MS });
    }
    if (url.pathname === '/enroll-redeem') {
      if (this.env.LEGACY_ENROLLMENT_ENABLED !== 'true') return Response.json({ kind: 'disabled' });
      const code = String(body.code || '').trim().toUpperCase();
      const hash = await sha256Hex(code);
      const key = `ecode:${hash}`;
      const rec = await this.ctx.storage.get(key);
      if (!rec || rec.used || rec.expires < Date.now()) {
        if (rec && !rec.used) {
          rec.attempts += 1;
          if (rec.attempts >= ENROLL_MAX_ATTEMPTS) rec.used = true; // burned
          await this.ctx.storage.put({ [key]: rec });
        }
        return Response.json({ kind: 'invalid' });
      }
      const token = generateToken();
      const tokenHash = await sha256Hex(`Bearer ${token}`);
      rec.used = true;
      await this.ctx.storage.put({
        [key]: rec,
        [`itok:${tokenHash}`]: {
          created: Date.now(),
          label: String(body.label || '').slice(0, 40),
        },
      });
      return Response.json({ kind: 'ok', token });
    }
    if (url.pathname === '/token-check') {
      const rec = await this.ctx.storage.get(`itok:${body.tokenHash}`);
      if (rec && rec.sub) {
        // Identity-approved device: still valid only while that Google
        // subject remains on the allowlist (fail closed).
        const allow = (await this.ctx.storage.get('allow-v1')) || [];
        if (!allow.some(a => a.sub === rec.sub)) return Response.json({ ok: false });
      }
      return Response.json({ ok: !!rec });
    }
    if (url.pathname === '/token-revoke') {
      await this.ctx.storage.delete(`itok:${body.tokenHash}`);
      return Response.json({ ok: true });
    }
    return Response.json({ error: 'not found' }, { status: 404 });
  }
}

// Unambiguous alphabet (no 0/O/1/I/L), grouped for reading aloud to a
// family member: XXXX-XXXX-XXXX, ~60 bits, rejection-sampled.
function generateEnrollCode() {
  const alphabet = 'ABCDEFGHJKMNPQRSTUVWXYZ23456789';
  const chars = [];
  while (chars.length < 12) {
    const buf = new Uint8Array(12);
    crypto.getRandomValues(buf);
    for (const b of buf) {
      if (b < 248 && chars.length < 12) chars.push(alphabet[b % 31]);
    }
  }
  return `${chars.slice(0, 4).join('')}-${chars.slice(4, 8).join('')}-${chars.slice(8).join('')}`;
}

function generateToken() {
  const buf = new Uint8Array(32);
  crypto.getRandomValues(buf);
  return btoa(String.fromCharCode(...buf))
    .replaceAll('+', '-')
    .replaceAll('/', '_')
    .replaceAll('=', '');
}

async function sha256Hex(text) {
  const digest = await crypto.subtle.digest(
    'SHA-256',
    new TextEncoder().encode(text)
  );
  return [...new Uint8Array(digest)]
    .map((b) => b.toString(16).padStart(2, '0'))
    .join('');
}
const WHISPER_MODEL = '@cf/openai/whisper-large-v3-turbo';

export function checkAuth(request, env) {
  const tokens = (env.API_TOKENS || '')
    .split(',')
    .map((t) => t.trim())
    .filter(Boolean);
  if (tokens.length === 0) return false; // misconfigured: refuse, never open
  const header = request.headers.get('Authorization') || '';
  const m = header.match(/^Bearer (.+)$/);
  return !!m && tokens.includes(m[1]);
}

// Full authorization for /v1/transcribe: a static API_TOKENS entry, or a
// per-phone token issued through enrollment (checked in the account-wide
// coordinator). The check happens before any budget or AI work.
async function isAuthorized(request, env) {
  if (checkAuth(request, env)) return true;
  const header = request.headers.get('Authorization') || '';
  if (!/^Bearer .+$/.test(header) || !env.JOB_COORDINATOR) return false;
  const tokenHash = await sha256Hex(header);
  const account = env.JOB_COORDINATOR.get(
    env.JOB_COORDINATOR.idFromName('account')
  );
  const resp = await account.fetch('https://coordinator.internal/token-check', {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ tokenHash }),
  });
  const data = await resp.json();
  return !!data.ok;
}

// Admin routes mint enrollment codes and revoke lost phones. A missing or
// wrong ADMIN_TOKEN answers 404 - the route's existence is not advertised.
function checkAdmin(request, env) {
  if (!env.ADMIN_TOKEN) return false;
  const header = request.headers.get('Authorization') || '';
  const m = header.match(/^Bearer (.+)$/);
  return !!m && m[1] === env.ADMIN_TOKEN;
}

// Reads at most MAX_AUDIO_BYTES + 1 bytes of a request body, chunk by chunk.
// Returns { bytes, tooLarge }. tooLarge is set as soon as the cap is crossed
// and the reader is cancelled - the rest of the body is never pulled into
// memory, whatever Content-Length said (or didn't).
export async function readBoundedBody(request, maxBytes) {
  if (!request.body) return { bytes: new Uint8Array(0), tooLarge: false };
  const reader = request.body.getReader();
  const chunks = [];
  let total = 0;
  let tooLarge = false;
  try {
    for (;;) {
      const { done, value } = await reader.read();
      if (done) break;
      total += value.byteLength;
      if (total > maxBytes) {
        tooLarge = true;
        break;
      }
      chunks.push(value);
    }
  } finally {
    if (tooLarge) await reader.cancel().catch(() => {});
    reader.releaseLock();
  }
  const bytes = new Uint8Array(Math.min(total, maxBytes));
  let offset = 0;
  for (const c of chunks) {
    bytes.set(c, offset);
    offset += c.byteLength;
  }
  return { bytes, tooLarge };
}

// Exact duration from a RIFF/WAV file: data chunk bytes divided by the fmt
// chunk's byte rate. Returns null for non-WAV or malformed input - the
// caller then falls back to a conservative byte-size estimate, because
// duration is NEVER taken from the client.
export function wavDurationSeconds(bytes) {
  if (bytes.length < 44) return null;
  const dv = new DataView(bytes.buffer, bytes.byteOffset, bytes.length);
  if (dv.getUint32(0, false) !== 0x52494646) return null; // 'RIFF'
  if (dv.getUint32(8, false) !== 0x57415645) return null; // 'WAVE'
  let offset = 12;
  let byteRate = 0;
  let dataSize = 0;
  while (offset + 8 <= bytes.length) {
    const id = dv.getUint32(offset, false);
    const size = dv.getUint32(offset + 4, true);
    if (id === 0x666d7420 && size >= 16) {
      // 'fmt ' body: audioFormat(2) channels(2) sampleRate(4) byteRate(4)
      byteRate = dv.getUint32(offset + 8 + 8, true);
    }
    if (id === 0x64617461) {
      dataSize = Math.min(size, bytes.length - offset - 8); // 'data'
      break;
    }
    offset += 8 + size + (size % 2);
  }
  if (!byteRate || !dataSize) return null;
  return dataSize / byteRate;
}

// Server-side duration for budget accounting. WAV (the app's own
// recordings) is exact; anything else is a conservative upper bound at an
// assumed 32 kbps floor (4,000 bytes/s), clamped to the per-recording cap.
export function accountSeconds(bytes) {
  const wav = wavDurationSeconds(bytes);
  if (wav !== null) return Math.min(Math.max(Math.ceil(wav), 1), MAX_RECORDING_SECONDS);
  return Math.min(Math.max(Math.ceil(bytes.length / 4000), 1), MAX_RECORDING_SECONDS);
}

// nova-3 responses keep Deepgram's shape: paragraphs grouped per speaker.
// Speaker numbers become neutral Person 1 / Person 2 labels; the app keeps
// this text verbatim as the note's original transcript.
export function formatSpeakers(json) {
  const alt = json?.results?.channels?.[0]?.alternatives?.[0];
  const paragraphs = alt?.paragraphs?.paragraphs;
  if (!paragraphs) {
    return { text: (alt?.transcript || '').trim(), speakers: false };
  }
  const lines = [];
  let lastSpeaker = null;
  for (const p of paragraphs) {
    const label = `Person ${(p.speaker ?? 0) + 1}`;
    const text = (p.sentences || []).map((s) => s.text).join(' ').trim();
    if (!text) continue;
    lines.push(label !== lastSpeaker ? `${label}: ${text}` : text);
    lastSpeaker = label;
  }
  return { text: lines.join('\n\n'), speakers: true };
}

// Workers AI's audio schema takes base64 for these models (the binding's
// validator rejects byte arrays/typed arrays as a type mismatch). Chunked
// to avoid argument-limit blowups on multi-minute recordings.
function toBase64(bytes) {
  let bin = '';
  const CHUNK = 0x8000;
  for (let i = 0; i < bytes.length; i += CHUNK) {
    bin += String.fromCharCode.apply(null, bytes.subarray(i, i + CHUNK));
  }
  return btoa(bin);
}

async function transcribe(env, bytes, language = 'auto') {
  // One multilingual engine, no silent second model call. Auto omits the
  // language hint entirely; a manual hint is an optional recovery tool.
  const input = {
    audio: toBase64(bytes),
    task: 'transcribe',
    vad_filter: true,
    condition_on_previous_text: false,
  };
  if (language !== 'auto') input.language = language;
  const result = await env.AI.run(WHISPER_MODEL, input);
  return {
    text: (result.text || '').trim(),
    vtt: typeof result.vtt === 'string' ? result.vtt : '',
    speakers: false,
    engine: 'whisper-large-v3-turbo',
    requestedLanguage: language,
  };
}

// Generative summaries are suspended after a real wrong-language incident
// produced invented dates, places, quantities and advice. Audio and speech
// transcripts remain unchanged. This is a deliberate feature restriction,
// not a claim that an empty summary validates the transcript.
export async function summarize(_env, _transcript) {
  return '';
}

export function safeTranscriptPayload(payload) {
  return {
    ...payload,
    summary: '',
    summaryStatus: 'disabled-for-safety',
  };
}


// ---------------------------------------------------------------------------
// Family Google-identity allowlist.
//
// A device may be approved automatically only when its request carries a
// Google ID token that this Worker verifies itself (signature against
// Google's published keys, issuer, audience, authorized party, expiry,
// issue time, nonce, verified email) AND the verified identity is on the
// owner-managed allowlist stored in the Durable Object. The allowlist starts
// empty, so nobody is auto-approved until the owner adds addresses.
// Criteria follow Google's server-side ID token guidance
// (developers.google.com/identity/gsi/web/guides/verify-google-id-token and
// developers.google.com/identity/openid-connect/openid-connect).
// Tokens, emails and subjects are never logged.
// ---------------------------------------------------------------------------
const GOOGLE_JWKS_URL = 'https://www.googleapis.com/oauth2/v3/certs';
const GOOGLE_ISSUERS = ['accounts.google.com', 'https://accounts.google.com'];
const MAX_ALLOWLIST = 20;
const googleKeyCache = { keys: null, expiresAt: 0, lastFetchAt: 0 };

function listFromEnv(value) {
  return String(value || '').split(',').map(v => v.trim()).filter(Boolean);
}

function b64urlBytes(text) {
  const b64 = String(text).replace(/-/g, '+').replace(/_/g, '/');
  const bin = atob(b64 + '='.repeat((4 - (b64.length % 4)) % 4));
  const out = new Uint8Array(bin.length);
  for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
  return out;
}

function b64urlJson(text) {
  return JSON.parse(new TextDecoder().decode(b64urlBytes(text)));
}

// Google's signing keys rotate; honor Cache-Control max-age (bounded), and
// refetch at most once a minute when a token names an unknown key id.
export async function getGoogleKeys({ force = false, fetchImpl = fetch, now = Date.now() } = {}) {
  if (!force && googleKeyCache.keys && now < googleKeyCache.expiresAt) return googleKeyCache.keys;
  if (force && now - googleKeyCache.lastFetchAt < 60000 && googleKeyCache.keys) return googleKeyCache.keys;
  googleKeyCache.lastFetchAt = now;
  const response = await fetchImpl(GOOGLE_JWKS_URL, { headers: { Accept: 'application/json' } });
  if (!response.ok) throw new Error('keys-unavailable');
  const data = await response.json();
  if (!data || !Array.isArray(data.keys) || data.keys.length === 0) throw new Error('keys-unavailable');
  const maxAge = Number(/max-age=(\d+)/i.exec(response.headers.get('Cache-Control') || '')?.[1]);
  const ttl = Math.min(86400, Math.max(0, Number.isFinite(maxAge) ? maxAge : 3600));
  googleKeyCache.keys = data.keys;
  googleKeyCache.expiresAt = now + ttl * 1000;
  return data.keys;
}

export function resetGoogleKeyCache() {
  googleKeyCache.keys = null;
  googleKeyCache.expiresAt = 0;
  googleKeyCache.lastFetchAt = 0;
}

// Returns { sub, email, hd, iat } for a valid token, or throws Error(code). Every
// failure is a rejection (fail closed). `getKeys(force)` is injectable for
// tests.
export async function verifyGoogleIdToken(token, opts) {
  const { audiences, authorizedParties = [], nonce, now = Date.now(), maxAgeSeconds = 3600, getKeys = (force) => getGoogleKeys({ force }) } = opts;
  if (typeof token !== 'string' || token.length < 20 || token.length > 4096) throw new Error('malformed');
  if (!audiences || audiences.length === 0) throw new Error('not-configured');
  if (typeof nonce !== 'string' || !nonce) throw new Error('nonce-required');
  const parts = token.split('.');
  if (parts.length !== 3 || parts.some(p => !/^[A-Za-z0-9_-]+$/.test(p))) throw new Error('malformed');
  let header; let claims;
  try { header = b64urlJson(parts[0]); claims = b64urlJson(parts[1]); } catch (_) { throw new Error('malformed'); }
  if (!header || header.alg !== 'RS256' || typeof header.kid !== 'string') throw new Error('bad-algorithm');
  if (!claims || typeof claims !== 'object') throw new Error('malformed');
  let keys = await getKeys(false);
  let jwk = keys.find(k => k.kid === header.kid && k.kty === 'RSA');
  if (!jwk) {
    keys = await getKeys(true);
    jwk = keys.find(k => k.kid === header.kid && k.kty === 'RSA');
  }
  if (!jwk) throw new Error('unknown-key');
  const key = await crypto.subtle.importKey('jwk', { kty: 'RSA', n: jwk.n, e: jwk.e, alg: 'RS256', ext: true }, { name: 'RSASSA-PKCS1-v1_5', hash: 'SHA-256' }, false, ['verify']);
  const ok = await crypto.subtle.verify('RSASSA-PKCS1-v1_5', key, b64urlBytes(parts[2]), new TextEncoder().encode(parts[0] + '.' + parts[1]));
  if (!ok) throw new Error('bad-signature');
  const nowSec = Math.floor(now / 1000);
  if (!GOOGLE_ISSUERS.includes(claims.iss)) throw new Error('bad-issuer');
  if (typeof claims.aud !== 'string' || !audiences.includes(claims.aud)) throw new Error('bad-audience');
  if (claims.azp !== undefined && (typeof claims.azp !== 'string' || ![...audiences, ...authorizedParties].includes(claims.azp))) throw new Error('bad-party');
  if (!Number.isInteger(claims.exp) || nowSec >= claims.exp) throw new Error('expired');
  if (!Number.isInteger(claims.iat) || claims.iat > nowSec + 60 || nowSec - claims.iat > maxAgeSeconds) throw new Error('bad-issue-time');
  if (claims.nonce !== nonce) throw new Error('bad-nonce');
  if (typeof claims.sub !== 'string' || !/^[\x21-\x7e]{1,255}$/.test(claims.sub)) throw new Error('bad-subject');
  const email = typeof claims.email === 'string' ? claims.email.trim().toLowerCase() : '';
  const verified = claims.email_verified === true || claims.email_verified === 'true';
  if (!email || !verified || email.length > 254) throw new Error('email-unverified');
  // Google is authoritative only for gmail.com addresses, or verified
  // addresses of a Google Workspace/Cloud domain (hd present).
  const hd = typeof claims.hd === 'string' ? claims.hd.toLowerCase() : '';
  if (!email.endsWith('@gmail.com') && !hd) throw new Error('not-authoritative');
  return { sub: claims.sub, email, hd, iat: claims.iat };
}

export function normalizeAllowEmail(value) {
  const email = String(value || '').trim().toLowerCase();
  if (email.length > 254 || !/^[a-z0-9._%+-]+@[a-z0-9.-]+\.[a-z]{2,}$/.test(email)) return '';
  return email;
}

export default {
  async fetch(request, env) {
    const url = new URL(request.url);
    if (request.method === 'GET' && url.pathname === '/health') {
      return Response.json({ status: 'ok' });
    }
    if (url.pathname === '/manage' && request.method === 'GET') {
      return new Response(MANAGE_PAGE, { headers: { 'Content-Type': 'text/html; charset=utf-8', 'Cache-Control': 'no-store', 'Content-Security-Policy': "default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; connect-src 'self'; base-uri 'none'; frame-ancestors 'none'", 'X-Content-Type-Options': 'nosniff' } });
    }
    if (['/v1/device/request', '/v1/device/status', '/v1/device/disconnect', '/v1/admin/devices', '/v1/admin/device', '/v1/admin/allow'].includes(url.pathname) && request.method === 'POST') {
      const admin = url.pathname.startsWith('/v1/admin/');
      if (!env.JOB_COORDINATOR || (admin && !checkAdmin(request, env))) return Response.json({ status: 'unavailable' }, { status: 404 });
      if (!admin && env.RATE_LIMITER) {
        const rate = await env.RATE_LIMITER.limit({ key: 'device:' + (request.headers.get('CF-Connecting-IP') || 'unknown') });
        if (!rate.success) return Response.json({ status: 'rate-limited' }, { status: 429 });
      }
      const bounded = await readBoundedBody(request, 6144);
      if (bounded.tooLarge) return Response.json({ status: 'invalid' }, { status: 400 });
      let body;
      try { body = JSON.parse(new TextDecoder().decode(bounded.bytes)); } catch (_) { return Response.json({ status: 'invalid' }, { status: 400 }); }
      if (!body || typeof body !== 'object' || Array.isArray(body)) return Response.json({ status: 'invalid' }, { status: 400 });
      if (!admin && !/^[a-f0-9]{64}$/.test(String(body.secret || ''))) return Response.json({ status: 'invalid' }, { status: 400 });
      const account = env.JOB_COORDINATOR.get(env.JOB_COORDINATOR.idFromName('account'));
      if (url.pathname === '/v1/admin/allow') {
        const action = String(body.action || '');
        const email = normalizeAllowEmail(body.email);
        if (!['list', 'add', 'remove'].includes(action) || (action !== 'list' && !email)) return Response.json({ status: 'invalid' }, { status: 400 });
        const r = await account.fetch('https://coordinator.internal/allow-' + action, { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify({ email }) });
        return new Response(r.body, { headers: { 'Content-Type': 'application/json', 'Cache-Control': 'no-store' } });
      }
      const route = url.pathname === '/v1/device/request' ? '/device-request' : url.pathname === '/v1/device/status' ? '/device-status' : url.pathname === '/v1/device/disconnect' ? '/device-disconnect' : url.pathname === '/v1/admin/devices' ? '/device-list' : '/device-decide';
      const input = admin ? { id: String(body.id || ''), action: String(body.action || '') } : { hash: await sha256Hex('Bearer ' + body.secret), label: body.label };
      if(!admin && (route==='/device-disconnect'||(route==='/device-request'&&body.idToken!==undefined))){
        const user=env.JOB_COORDINATOR.get(env.JOB_COORDINATOR.idFromName(input.hash));
        const clear=await user.fetch('https://coordinator.internal/gemini-forget-consent',{method:'POST',body:'{}'});
        if(!clear.ok)return Response.json({status:'unavailable'},{status:503});
        const dragonflyClear=await user.fetch('https://coordinator.internal/dragonfly-revoke',{method:'POST',body:'{}'});
        if(!dragonflyClear.ok)return Response.json({status:'unavailable'},{status:503});
      }
      let identityReason;
      if (!admin && route === '/device-request' && body.idToken !== undefined) {
        // Require Google's signed nonce to equal the supplied secret's hash.
        // This is not hardware attestation; native nonce behavior is unverified.
        input.identityAttempted = true;
        try {
          input.identity = await verifyGoogleIdToken(body.idToken, {
            audiences: listFromEnv(env.GOOGLE_AUDIENCES),
            authorizedParties: listFromEnv(env.GOOGLE_AUTHORIZED_PARTIES),
            nonce: input.hash,
          });
        } catch (e) {
          identityReason = e.message === 'keys-unavailable' ? 'identity-unavailable' : 'identity-invalid';
        }
      }
      const response = await account.fetch('https://coordinator.internal' + route, { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify(input) });
      if (identityReason) {
        const data = await response.json();
        return Response.json({ ...data, reason: identityReason }, { headers: { 'Cache-Control': 'no-store' } });
      }
      return new Response(response.body, { headers: { 'Content-Type': 'application/json', 'Cache-Control': 'no-store' } });
    }
    // Enrollment: a one-time family code becomes this phone's own bearer
    // token. Disabled for new enrollments when family-only identity is configured.
    if (url.pathname === '/v1/enroll' && request.method === 'POST') {
      if (env.RATE_LIMITER) {
        const { success } = await env.RATE_LIMITER.limit({ key: 'enroll' });
        if (!success) {
          return Response.json(
            { status: 'failed', error: 'Too many attempts - wait a minute and try again.' },
            { status: 429 }
          );
        }
      }
      let code = '';
      try {
        const b = await request.json();
        code = String(b.code || '');
      } catch (_) {
        code = '';
      }
      if (!/^[A-Za-z0-9-]{6,32}$/.test(code.trim())) {
        return Response.json(
          { status: 'failed', error: 'That code did not work. Check it and try again.' },
          { status: 400 }
        );
      }
      if (!env.JOB_COORDINATOR) {
        return Response.json(
          { status: 'failed', error: 'Service misconfigured. The app will retry.' },
          { status: 500 }
        );
      }
      const account = env.JOB_COORDINATOR.get(
        env.JOB_COORDINATOR.idFromName('account')
      );
      const resp = await account.fetch(
        'https://coordinator.internal/enroll-redeem',
        {
          method: 'POST',
          headers: { 'Content-Type': 'application/json' },
          body: JSON.stringify({
            code,
            label: request.headers.get('X-Device-Label') || '',
          }),
        }
      );
      const data = await resp.json();
      if (data.kind !== 'ok') {
        return Response.json(
          { status: 'failed', error: 'That code did not work - it may have expired or already been used. Ask for a fresh one.' },
          { status: 403 }
        );
      }
      return Response.json({ status: 'ok', token: data.token });
    }
    // Admin: mint an enrollment code / revoke a phone's token. Not
    // advertised; a wrong or missing admin credential answers 404.
    if (url.pathname === '/v1/admin/enroll-code' && request.method === 'POST') {
      if (!checkAdmin(request, env) || !env.JOB_COORDINATOR) {
        return Response.json({ status: 'failed', error: 'Not found' }, { status: 404 });
      }
      const account = env.JOB_COORDINATOR.get(
        env.JOB_COORDINATOR.idFromName('account')
      );
      const resp = await account.fetch('https://coordinator.internal/enroll-new', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: '{}',
      });
      const data = await resp.json();
      if (data.kind === 'disabled') return Response.json({ status: 'family-sign-in-required' }, { status: 403 });
      return Response.json({ status: 'ok', code: data.code, expiresAt: data.expires });
    }
    if (url.pathname === '/v1/admin/revoke' && request.method === 'POST') {
      if (!checkAdmin(request, env) || !env.JOB_COORDINATOR) {
        return Response.json({ status: 'failed', error: 'Not found' }, { status: 404 });
      }
      let token = '';
      try {
        const b = await request.json();
        token = String(b.token || '');
      } catch (_) {
        token = '';
      }
      const tokenHash = await sha256Hex(`Bearer ${token}`);
      const account = env.JOB_COORDINATOR.get(
        env.JOB_COORDINATOR.idFromName('account')
      );
      await account.fetch('https://coordinator.internal/token-revoke', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ tokenHash }),
      });
      return Response.json({ status: 'ok' });
    }
    if (url.pathname === '/v1/notes/draft') return notesRoute(request,env,{isAuthorized,sha256Hex,readBoundedBody});
    if (url.pathname.startsWith('/v1/dragonfly/')) return dragonflyRoute(request,env,{isAuthorized,sha256Hex,readBoundedBody});
    if (url.pathname.startsWith('/v1/gemini/')) return geminiRoute(request,env,{isAuthorized,sha256Hex,readBoundedBody,wavDurationSeconds});
    if (url.pathname !== '/v1/transcribe' || request.method !== 'POST') {
      return Response.json(
        { status: 'failed', error: 'Not found' },
        { status: 404 }
      );
    }
    if (!(await isAuthorized(request, env))) {
      return Response.json(
        { status: 'failed', error: 'This app is not linked to the transcription service.' },
        { status: 401 }
      );
    }
    if (env.RATE_LIMITER) {
      const { success } = await env.RATE_LIMITER.limit({
        key: request.headers.get('Authorization'),
      });
      if (!success) {
        return Response.json(
          { status: 'failed', error: 'Too many requests - wait a minute and try again.' },
          { status: 429 }
        );
      }
    }
    const language = request.headers.get('X-Audio-Language') || 'auto';
    if (!['auto', 'te', 'hi', 'en'].includes(language)) {
      return Response.json({status:'failed', error:'Unsupported speech language setting.'}, {status:400});
    }
    const authHeader = request.headers.get('Authorization');
    const tokenHash = await sha256Hex(authHeader);
    const noteId = request.headers.get('X-Note-Id') || '';
    if (noteId && !/^[A-Za-z0-9_-]{1,80}$/.test(noteId)) {
      return Response.json(
        { status: 'failed', error: 'Bad note id.' },
        { status: 400 }
      );
    }
    if (!env.JOB_COORDINATOR) {
      // Deployed without the coordinator: budgets and idempotency are
      // unenforceable - refuse rather than run open.
      return Response.json(
        { status: 'failed', error: 'Service misconfigured. The app will retry.' },
        { status: 500 }
      );
    }
    // Read the body first: duration is derived from the actual bytes, so
    // nothing is budget-charged (or refused on a bad duration guess) before
    // the audio is really here.
    const { bytes, tooLarge } = await readBoundedBody(request, MAX_AUDIO_BYTES);
    if (tooLarge) {
      return Response.json(
        { status: 'failed', error: 'Recording too long for cloud transcription.' },
        { status: 413 }
      );
    }
    if (bytes.length === 0) {
      return Response.json(
        { status: 'failed', error: 'Empty audio.' },
        { status: 400 }
      );
    }
    const audioSeconds = accountSeconds(bytes);
    const coordinator = env.JOB_COORDINATOR.get(
      env.JOB_COORDINATOR.idFromName(tokenHash)
    );
    const doCall = (path, payload) =>
      coordinator.fetch(`https://coordinator.internal${path}`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify(payload),
      });
    const globalCall = (path, payload) =>
      env.JOB_COORDINATOR.get(env.JOB_COORDINATOR.idFromName('account')).fetch(
        `https://coordinator.internal${path}`,
        {
          method: 'POST',
          headers: { 'Content-Type': 'application/json' },
          body: JSON.stringify(payload),
        }
      );
    const beginResp = await doCall('/begin', { noteId, audioSeconds });
    const begin = await beginResp.json();
    if (begin.kind === 'done') {
      return Response.json(safeTranscriptPayload(begin.payload), { status: 200 });
    }
    if (begin.kind === 'inflight') {
      return Response.json(
        { status: 'pending', error: 'This recording is already being transcribed. The app will retry.' },
        { status: 202 }
      );
    }
    if (begin.kind === 'daily-limit') {
      return Response.json(
        { status: 'failed', error: 'Daily transcription limit reached for this phone. Resets tomorrow; on-device transcription still works.' },
        { status: 429 }
      );
    }
    if (begin.kind === 'seconds-limit') {
      return Response.json(
        { status: 'failed', error: 'Daily transcription minutes used up for this phone. Resets tomorrow; on-device transcription still works.' },
        { status: 429 }
      );
    }
    // Per-user budgets passed; charge the account-wide budget before the
    // model runs. If the account budget is spent, refund the user slot.
    const charge = await (await globalCall('/charge', { audioSeconds })).json();
    if (charge.kind === 'seconds-limit') {
      await doCall('/fail', { noteId, audioSeconds: 0 }).catch(() => {});
      return Response.json(
        { status: 'failed', error: "Today's shared transcription budget is used up. Resets tomorrow; on-device transcription still works." },
        { status: 429 }
      );
    }
    try {
      const out = await transcribe(env, bytes, language);
      if (!out.text) {
        await doCall('/fail', { noteId, audioSeconds }).catch(() => {});
        return Response.json(
          { status: 'failed', error: 'The service heard nothing usable in this recording.' },
          { status: 422 }
        );
      }
      const payload = {
        status: 'done',
        text: out.text,
        summary: '',
        summaryStatus: 'disabled-for-safety',
        speakers: out.speakers,
        vtt: out.vtt || '',
        engine: out.engine,
        requestedLanguage: out.requestedLanguage,
      };
      try {
        await doCall('/complete', { noteId, audioSeconds, payload });
      } catch (_) {
        // The user still gets their transcript; only the idempotency record
        // is lost, so a later retry may reprocess once (daily budgets bound
        // that). Never lose the result over a bookkeeping failure.
      }
      return Response.json(payload);
    } catch (e) {
      console.error('transcribe request failed:', e && (e.stack || e.message));
      await doCall('/fail', { noteId, audioSeconds }).catch(() => {});
      return Response.json(
        { status: 'failed', error: 'Transcription service error - the app will retry.' },
        { status: 500 }
      );
    }
  },
};


const MANAGE_PAGE = `<!doctype html><html lang="en"><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>Field Notes device access</title><style>body{font:17px system-ui;max-width:660px;margin:32px auto;padding:20px;color:#173a24}input,button{font:inherit;padding:12px;margin:6px 0;max-width:100%;box-sizing:border-box}input{width:100%}article{border-top:1px solid #ccc;padding:16px 0}button{margin-right:8px}small{display:block;color:#555}</style><h1>Field Notes device access</h1><p>New phones connect by signing in with a listed family Google account after the user agrees to cloud transcription. Phone names are self-reported, not verified identities. Requesting access never sends audio.</p><label>Owner admin credential<input id="credential" type="password" autocomplete="off"></label><button id="load">Sign in / Refresh devices</button><p id="status" role="status"></p><h2>Family Google accounts</h2><p>Only listed Google accounts can connect a new phone. Adding an email does not upload audio. Removing one revokes phones connected through that account. Existing separate legacy credentials are not removed here.</p><form id="add-member"><label>Google account email<input id="member-email" type="email" maxlength="254" required autocomplete="off"></label><button>Add family account</button></form><section id="members"></section><h2>Phones</h2><section id="devices"></section><script>
let admin='';const status=document.getElementById('status');
async function api(path,body){const r=await fetch(path,{method:'POST',headers:{'Content-Type':'application/json','Authorization':'Bearer '+admin},body:JSON.stringify(body)});if(!r.ok)throw Error('Could not authenticate or reach the service.');return r.json()}
async function load(){try{admin=document.getElementById('credential').value||admin;document.getElementById('credential').value='';await loadMembers();const d=await api('/v1/admin/devices',{});status.textContent='Approved-device limit: '+d.approvedLimit+'. Shared daily free capacity is unchanged.';const list=document.getElementById('devices');list.replaceChildren();for(const dev of d.devices){const a=document.createElement('article');const t=document.createElement('strong');t.textContent=dev.label;a.append(t);const p=document.createElement('small');p.textContent=dev.state+' | Requested '+new Date(dev.created).toLocaleString()+((dev.state==='pending'&&!d.legacyEnrollmentEnabled)?' | Add the family Google account above, then sign in on this phone. Manual approval and enrollment codes are off.':'');a.append(p);for(const action of (dev.state==='pending'?(d.legacyEnrollmentEnabled?['approve','reject']:['reject']):dev.state==='approved'?['revoke']:[])){const b=document.createElement('button');b.textContent=action[0].toUpperCase()+action.slice(1);b.onclick=async()=>{if(!confirm(action+' access for '+dev.label+'? Only do this if you recognize this phone.'))return;try{const result=await api('/v1/admin/device',{id:dev.id,action});if(result.status==='capacity'){status.textContent='Device limit reached. Revoke an unused device first.';return}await load()}catch(e){status.textContent=e.message}};a.append(b)}list.append(a)}if(!d.devices.length)list.textContent='No devices have requested access.'}catch(e){admin='';status.textContent=e.message}}
async function loadMembers(){const d=await api('/v1/admin/allow',{action:'list'});const list=document.getElementById('members');list.replaceChildren();for(const member of d.members){const a=document.createElement('article');const label=document.createElement('strong');label.textContent=member.email;a.append(label);const info=document.createElement('small');info.textContent=member.signedIn?'Google identity connected':'Waiting for Google sign-in';a.append(info);const b=document.createElement('button');b.textContent='Remove';b.onclick=async()=>{if(!confirm('Remove '+member.email+' and revoke its connected phones?'))return;try{const r=await api('/v1/admin/allow',{action:'remove',email:member.email});await load();status.textContent='Family account removed. Connected phones revoked: '+(r.revoked||0)+'.'}catch(e){status.textContent=e.message}};a.append(b);list.append(a)}if(!d.members.length)list.textContent='No family accounts added. New phones cannot connect.'}
document.getElementById('add-member').onsubmit=async event=>{event.preventDefault();if(!admin){status.textContent='Sign in with the owner credential first.';return}const email=document.getElementById('member-email').value.trim();if(document.getElementById('member-review'))return;const review=document.createElement('section');review.id='member-review';review.setAttribute('role','region');review.setAttribute('aria-label','Confirm family account');const message=document.createElement('p');message.textContent='Allow '+email+' to connect phones for cloud transcription? This does not share saved recordings or invite a Cloudflare dashboard member.';review.append(message);const cancel=document.createElement('button');cancel.type='button';cancel.textContent='Cancel';cancel.onclick=()=>review.remove();review.append(cancel);const confirm=document.createElement('button');confirm.type='button';confirm.textContent='Confirm family account';review.append(confirm);document.getElementById('add-member').after(review);confirm.focus();confirm.onclick=async()=>{confirm.disabled=true;cancel.disabled=true;try{const r=await api('/v1/admin/allow',{action:'add',email});if(r.status==='capacity'){status.textContent='Family account limit reached. Remove an unused account first.';review.remove();return}if(!['added','exists'].includes(r.status))throw Error('Account was not added. Check the email and try again.');document.getElementById('member-email').value='';review.remove();await load()}catch(e){status.textContent=e.message;review.remove()}}};
document.getElementById('load').onclick=load;
</script></html>`;
