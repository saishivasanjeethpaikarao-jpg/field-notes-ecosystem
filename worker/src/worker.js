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

  async fetch(request) {
    const url = new URL(request.url);
    const body = await request.json();
    const day = dayKey();
    if (url.pathname === '/begin') {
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
    // Device requests reuse the existing account object. Only hashes are stored.
    if (url.pathname.startsWith('/device-')) {
      const devices = (await this.ctx.storage.get('devices-v1')) || [];
      const now = Date.now();
      const approvedLimit = Math.max(1, Math.min(20, Number(this.env.DEVICE_APPROVAL_LIMIT) || 5));
      const pendingLimit = Math.max(1, Math.min(128, Number(this.env.DEVICE_PENDING_LIMIT) || 32));
      const active = devices.filter(d => d.state === 'approved');
      const pending = devices.filter(d => d.state === 'pending');
      if (url.pathname === '/device-request') {
        const existing = devices.find(d => d.hash === body.hash);
        if (existing) return Response.json({ status: existing.state });
        if (pending.length >= pendingLimit) return Response.json({ status: 'capacity' });
        const rec = { hash: body.hash, label: String(body.label || 'Field Notes phone').slice(0, 60), created: now, state: 'pending' };
        // Keep bounded terminal history so revoked/rejected phones keep a clear status.
        // Trimming history never restores the independently removed token.
        const terminal = devices.filter(d => d.state === 'revoked' || d.state === 'rejected').slice(-128);
        await this.ctx.storage.put({ 'devices-v1': [...active, ...pending, ...terminal, rec] });
        return Response.json({ status: 'pending' });
      }
      if (url.pathname === '/device-status') {
        const rec = devices.find(d => d.hash === body.hash);
        return Response.json({ status: rec?.state || 'not-requested' });
      }
      if (url.pathname === '/device-list') return Response.json({ devices: devices.map(d => ({ id: d.hash, label: d.label, created: d.created, state: d.state })), approvedLimit });
      if (url.pathname === '/device-decide') {
        const rec = devices.find(d => d.hash === body.id);
        if (!rec) return Response.json({ status: 'not-found' });
        if (body.action === 'approve') {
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
    if (url.pathname === '/enroll-new') {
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
const SUMMARY_MODEL = '@cf/meta/llama-3.2-3b-instruct';
const NOVA_MODEL = '@cf/deepgram/nova-3';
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

async function transcribe(env, bytes) {
  // Primary: nova-3 with speaker separation. The diarize/detect_language
  // params follow Cloudflare's Workers AI docs for this model; until the
  // first live call verifies them, any failure falls back to whisper and the
  // result honestly says speakers were not separated.
  // nova-3's official binding shape (cloudflare-docs DeepgramNova code
  // component): audio.body is a ReadableStream, and the call must pass
  // { returnRawResponse: true } - the response is Deepgram's raw JSON.
  try {
    const stream = new ReadableStream({
      start(c) {
        c.enqueue(bytes);
        c.close();
      },
    });
    const resp = await env.AI.run(
      NOVA_MODEL,
      {
        audio: { body: stream, contentType: 'audio/wav' },
        diarize: true,
        detect_language: true,
        smart_format: true,
      },
      { returnRawResponse: true }
    );
    if (!resp.ok) throw new Error(`nova-3 HTTP ${resp.status}`);
    const result = await resp.json();
    const { text, speakers } = formatSpeakers(result);
    if (text) return { text, speakers, engine: 'nova-3' };
    throw new Error('nova-3 returned no text');
  } catch (e) {
    console.error('nova-3 failed, falling back to whisper:', e && e.message);
    try {
      const result = await env.AI.run(WHISPER_MODEL, {
        audio: toBase64(bytes),
      });
      return {
        text: (result.text || '').trim(),
        speakers: false,
        engine: 'whisper-large-v3-turbo',
      };
    } catch (e2) {
      console.error('whisper fallback failed:', e2 && e2.message);
      throw e2;
    }
  }
}

// One or two plain lines: what was seen and what needs doing. The transcript
// is always kept verbatim; the summary is a reading aid, never a
// replacement. Failures here must not lose the transcript.
export async function summarize(env, transcript) {
  const result = await env.AI.run(SUMMARY_MODEL, {
    messages: [
      {
        role: 'system',
        content:
          'You summarize field visit notes for an agriculture scientist. ' +
          'Write 1-2 short plain sentences in English: what was observed and ' +
          'any action mentioned (spray, irrigate, order, visit, call). ' +
          'Keep every name, quantity, rate and date exactly as spoken. ' +
          'No advice, no additions, no pleasantries.',
      },
      { role: 'user', content: transcript },
    ],
    max_tokens: 120,
  });
  return (result.response || '').trim();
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
    if (['/v1/device/request', '/v1/device/status', '/v1/admin/devices', '/v1/admin/device'].includes(url.pathname) && request.method === 'POST') {
      const admin = url.pathname.startsWith('/v1/admin/');
      if (!env.JOB_COORDINATOR || (admin && !checkAdmin(request, env))) return Response.json({ status: 'unavailable' }, { status: 404 });
      if (!admin && env.RATE_LIMITER) {
        const rate = await env.RATE_LIMITER.limit({ key: 'device:' + (request.headers.get('CF-Connecting-IP') || 'unknown') });
        if (!rate.success) return Response.json({ status: 'rate-limited' }, { status: 429 });
      }
      const bounded = await readBoundedBody(request, 2048);
      if (bounded.tooLarge) return Response.json({ status: 'invalid' }, { status: 400 });
      let body;
      try { body = JSON.parse(new TextDecoder().decode(bounded.bytes)); } catch (_) { return Response.json({ status: 'invalid' }, { status: 400 }); }
      if (!body || typeof body !== 'object' || Array.isArray(body)) return Response.json({ status: 'invalid' }, { status: 400 });
      if (!admin && !/^[a-f0-9]{64}$/.test(String(body.secret || ''))) return Response.json({ status: 'invalid' }, { status: 400 });
      const account = env.JOB_COORDINATOR.get(env.JOB_COORDINATOR.idFromName('account'));
      const route = url.pathname === '/v1/device/request' ? '/device-request' : url.pathname === '/v1/device/status' ? '/device-status' : url.pathname === '/v1/admin/devices' ? '/device-list' : '/device-decide';
      const input = admin ? { id: String(body.id || ''), action: String(body.action || '') } : { hash: await sha256Hex('Bearer ' + body.secret), label: body.label };
      const response = await account.fetch('https://coordinator.internal' + route, { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify(input) });
      return new Response(response.body, { headers: { 'Content-Type': 'application/json', 'Cache-Control': 'no-store' } });
    }
    // Enrollment: a one-time family code becomes this phone's own bearer
    // token. No account, no signup, no personal data.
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
      return Response.json(begin.payload, { status: 200 });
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
      const out = await transcribe(env, bytes);
      if (!out.text) {
        await doCall('/fail', { noteId, audioSeconds }).catch(() => {});
        return Response.json(
          { status: 'failed', error: 'The service heard nothing usable in this recording.' },
          { status: 422 }
        );
      }
      let summary = '';
      try {
        summary = await summarize(env, out.text.slice(0, SUMMARY_INPUT_CHARS));
      } catch (_) {
        summary = ''; // transcript alone is still a good result
      }
      const payload = {
        status: 'done',
        text: out.text,
        summary,
        speakers: out.speakers,
        engine: out.engine,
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


const MANAGE_PAGE = `<!doctype html><html lang="en"><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>Field Notes device access</title><style>body{font:17px system-ui;max-width:660px;margin:32px auto;padding:20px;color:#173a24}input,button{font:inherit;padding:12px;margin:6px 0;max-width:100%;box-sizing:border-box}input{width:100%}article{border-top:1px solid #ccc;padding:16px 0}button{margin-right:8px}small{display:block;color:#555}</style><h1>Field Notes device access</h1><p>Approve only a phone you recognize and whose user agreed to cloud transcription. Names are supplied by the requesting phone, not verified identities. Audio is never sent by requesting access.</p><label>Owner admin credential<input id="credential" type="password" autocomplete="off"></label><button id="load">Sign in / Refresh devices</button><p id="status" role="status"></p><section id="devices"></section><script>
let admin='';const status=document.getElementById('status');
async function api(path,body){const r=await fetch(path,{method:'POST',headers:{'Content-Type':'application/json','Authorization':'Bearer '+admin},body:JSON.stringify(body)});if(!r.ok)throw Error('Could not authenticate or reach the service.');return r.json()}
async function load(){try{admin=document.getElementById('credential').value||admin;document.getElementById('credential').value='';const d=await api('/v1/admin/devices',{});status.textContent='Approved-device limit: '+d.approvedLimit+'. Shared daily free capacity is unchanged.';const list=document.getElementById('devices');list.replaceChildren();for(const dev of d.devices){const a=document.createElement('article');const t=document.createElement('strong');t.textContent=dev.label;a.append(t);const p=document.createElement('small');p.textContent=dev.state+' | Requested '+new Date(dev.created).toLocaleString();a.append(p);for(const action of (dev.state==='pending'?['approve','reject']:dev.state==='approved'?['revoke']:[])){const b=document.createElement('button');b.textContent=action[0].toUpperCase()+action.slice(1);b.onclick=async()=>{if(!confirm(action+' access for '+dev.label+'? Only do this if you recognize this phone.'))return;try{const result=await api('/v1/admin/device',{id:dev.id,action});if(result.status==='capacity'){status.textContent='Device limit reached. Revoke an unused device first.';return}await load()}catch(e){status.textContent=e.message}};a.append(b)}list.append(a)}if(!d.devices.length)list.textContent='No devices have requested access.'}catch(e){admin='';status.textContent=e.message}}
document.getElementById('load').onclick=load;
</script></html>`;
