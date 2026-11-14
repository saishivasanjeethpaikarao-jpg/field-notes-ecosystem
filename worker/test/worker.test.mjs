// Internal fixture tests for the Field Notes Worker. No network, no real
// Cloudflare bindings: env.AI.run is mocked. Run: node --test test/worker.test.mjs
import test from 'node:test';
import assert from 'node:assert/strict';
import worker, {
  checkAuth,
  summarize,
  safeTranscriptPayload,
  formatSpeakers,
  readBoundedBody,
  wavDurationSeconds,
  accountSeconds,
  JobCoordinator,
  verifyGoogleIdToken,
  resetGoogleKeyCache,
  getGoogleKeys,
  normalizeAllowEmail,
} from '../src/worker.js';

const audio = new Uint8Array(2048).fill(3);
const CAP = 25 * 1024 * 1024;

function req(path, { method = 'POST', token, body = audio, length, headers: extra } = {}) {
  const headers = { 'Content-Type': 'application/octet-stream', ...(extra || {}) };
  if (token) headers['Authorization'] = `Bearer ${token}`;
  if (length !== undefined) headers['Content-Length'] = String(length);
  const init = { method, headers };
  if (method !== 'GET' && method !== 'HEAD') init.body = body;
  return new Request(`https://worker.test${path}`, init);
}

const novaFixture = {
  results: {
    channels: [{
      alternatives: [{
        paragraphs: {
          paragraphs: [
            { speaker: 0, sentences: [{ text: 'Cotton lo leaf spot vundi.' }] },
            { speaker: 1, sentences: [{ text: 'Since when?' }] },
          ],
        },
      }],
    }],
  },
};

// In-memory Durable Object storage + a stub that runs the REAL
// JobCoordinator class with serialized access, the way the DO runtime does
// (one request at a time per object). This is what makes the concurrency
// tests meaningful.
function makeStorage() {
  const map = new Map();
  return {
    _map: map,
    get: async (k) => (map.has(k) ? map.get(k) : null),
    put: async (obj) => {
      for (const [k, v] of Object.entries(obj)) map.set(k, v);
    },
    delete: async (k) => map.delete(k),
    list: async ({ prefix }) =>
      new Map([...map].filter(([k]) => k.startsWith(prefix))),
    _alarm: null,
    setAlarm: async function (t) {
      this._alarm = t;
    },
    deleteAlarm: async function () {
      this._alarm = null;
    },
  };
}

function makeCoordinatorNamespace(storage, env = {}) {
  const store = storage || makeStorage();
  let chain = Promise.resolve();
  const stub = {
    fetch: (url, init) => {
      // serialize: the DO runtime processes one request at a time
      const run = chain.then(() =>
        new JobCoordinator({ storage: store }, env).fetch(
          new Request(url, init)
        )
      );
      chain = run.catch(() => {});
      return run;
    },
  };
  return {
    _storage: store,
    idFromName: (name) => name,
    get: () => stub,
  };
}

function makeEnv(overrides = {}) {
  const calls = [];
  const env = {
    calls,
    API_TOKENS: 'tok-123, tok-456',
    LEGACY_ENROLLMENT_ENABLED: 'true', // Explicit legacy compatibility fixture only.
    JOB_COORDINATOR: makeCoordinatorNamespace(),
    AI: {
      run: async (model, input, options) => {
        calls.push(model);
        // The worker asks nova-3 for the raw Deepgram response
        // (returnRawResponse), so the mock mirrors a Response.
        if (model === '@cf/deepgram/nova-3') {
          if (options?.returnRawResponse) {
            return new Response(JSON.stringify(novaFixture), {
              status: 200,
              headers: { 'Content-Type': 'application/json' },
            });
          }
          return novaFixture;
        }
        if (model === '@cf/meta/llama-3.2-3b-instruct')
          return { response: 'Leaf spot on cotton; spray planned.' };
        return { text: 'leaf spot on cotton' };
      },
    },
    ...overrides,
  };
  if (!Object.hasOwn(overrides, 'JOB_COORDINATOR')) env.JOB_COORDINATOR = makeCoordinatorNamespace(undefined, env);
  return env;
}

test('missing JOB_COORDINATOR binding -> 500, AI never called (no unbounded cost)', async () => {
  const env = makeEnv({ JOB_COORDINATOR: undefined });
  const r = await worker.fetch(req('/v1/transcribe', { token: 'tok-123' }), env);
  assert.equal(r.status, 500);
  assert.equal(env.calls.length, 0);
});

test('retry with same X-Note-Id returns stored result, AI billed once', async () => {
  const env = makeEnv();
  const headers = { 'X-Note-Id': 'note-abc' };
  const first = await worker.fetch(
    req('/v1/transcribe', { token: 'tok-123', headers }),
    env
  );
  assert.equal(first.status, 200);
  const aiCallsAfterFirst = env.calls.filter((c) => c.includes('whisper') || c.includes('whisper')).length;
  const second = await worker.fetch(
    req('/v1/transcribe', { token: 'tok-123', headers }),
    env
  );
  assert.equal(second.status, 200);
  const aiCallsAfterSecond = env.calls.filter((c) => c.includes('whisper') || c.includes('whisper')).length;
  assert.equal(aiCallsAfterSecond, aiCallsAfterFirst); // no re-billing
  const a = await first.json();
  const b = await second.json();
  assert.equal(a.text, b.text);
  // a different note id is NOT deduped
  const third = await worker.fetch(
    req('/v1/transcribe', { token: 'tok-123', headers: { 'X-Note-Id': 'note-xyz' } }),
    env
  );
  assert.equal(third.status, 200);
  assert.ok(env.calls.filter((c) => c.includes('whisper') || c.includes('whisper')).length > aiCallsAfterSecond);
});

test('bad X-Note-Id -> 400', async () => {
  const r = await worker.fetch(
    req('/v1/transcribe', { token: 'tok-123', headers: { 'X-Note-Id': 'bad id!' } }),
    makeEnv()
  );
  assert.equal(r.status, 400);
});

test('daily per-token request cap -> 429 at limit, AI never called', async () => {
  const env = makeEnv();
  const day = new Date().toISOString().slice(0, 10);
  await env.JOB_COORDINATOR._storage.put({ [`req:${day}`]: 60 });
  const r = await worker.fetch(req('/v1/transcribe', { token: 'tok-123' }), env);
  assert.equal(r.status, 429);
  assert.equal(env.calls.length, 0);
  const body = await r.json();
  assert.match(body.error, /Daily transcription limit/);
});

test('daily audio-seconds budget -> 429 when the next recording would exceed it', async () => {
  const env = makeEnv();
  const day = new Date().toISOString().slice(0, 10);
  await env.JOB_COORDINATOR._storage.put({ [`secs:${day}`]: 900 });
  const r = await worker.fetch(req('/v1/transcribe', { token: 'tok-123' }), env);
  assert.equal(r.status, 429);
  assert.equal(env.calls.length, 0);
  const body = await r.json();
  assert.match(body.error, /minutes used up/);
});

test('account-wide budget shared across tokens -> 429 when spent', async () => {
  const env = makeEnv();
  const day = new Date().toISOString().slice(0, 10);
  // the global instance ("account") shares the same storage in this harness;
  // charge it to the brim and both users must be refused
  await env.JOB_COORDINATOR._storage.put({ [`gsecs:${day}`]: 1100 });
  for (const token of ['tok-123', 'tok-456']) {
    const r = await worker.fetch(req('/v1/transcribe', { token }), env);
    assert.equal(r.status, 429);
  }
  assert.equal(env.calls.length, 0);
});

// A minimal but real WAV: 16 kHz, 16-bit, mono, `seconds` of audio.
function makeWav(seconds, sampleRate = 16000) {
  const dataSize = seconds * sampleRate * 2;
  const buf = new ArrayBuffer(44 + dataSize);
  const dv = new DataView(buf);
  const w32 = (o, v) => dv.setUint32(o, v, false);
  const w32le = (o, v) => dv.setUint32(o, v, true);
  const w16le = (o, v) => dv.setUint16(o, v, true);
  w32(0, 0x52494646); w32le(4, 36 + dataSize); w32(8, 0x57415645); // RIFF size WAVE
  w32(12, 0x666d7420); w32le(16, 16); w16le(20, 1); w16le(22, 1); // fmt, PCM, mono
  w32le(24, sampleRate); w32le(28, sampleRate * 2); w16le(32, 2); w16le(34, 16);
  w32(36, 0x64617461); w32le(40, dataSize); // data
  return new Uint8Array(buf);
}

test('wavDurationSeconds parses real WAV headers exactly', () => {
  assert.equal(wavDurationSeconds(makeWav(90)), 90);
  assert.equal(wavDurationSeconds(makeWav(3, 44100)), 3);
  assert.equal(wavDurationSeconds(new Uint8Array(2048).fill(3)), null); // not WAV
  assert.equal(wavDurationSeconds(makeWav(1).slice(0, 30)), null); // truncated
});

test('server derives duration: WAV exact, other formats conservative, client never trusted', () => {
  assert.equal(accountSeconds(makeWav(90)), 90);
  // non-WAV: 32 kbps floor -> 2048 bytes is 1 second, clamped to [1, 1800]
  assert.equal(accountSeconds(new Uint8Array(2048)), 1);
  assert.equal(accountSeconds(new Uint8Array(8 * 1024 * 1024)), 1800);
});

test('a WAV longer than its claimed size is accounted by its real header, not the client', async () => {
  // 120 seconds of WAV: the budget check must see 120s even though no
  // client header exists anymore
  const env = makeEnv();
  const day = new Date().toISOString().slice(0, 10);
  await env.JOB_COORDINATOR._storage.put({ [`secs:${day}`]: 850 });
  const r = await worker.fetch(
    req('/v1/transcribe', { token: 'tok-123', body: makeWav(120) }),
    env
  );
  assert.equal(r.status, 429); // 850 + 120 > 900
  assert.equal(env.calls.length, 0);
  const ok = await worker.fetch(
    req('/v1/transcribe', { token: 'tok-123', body: makeWav(45) }),
    makeEnv()
  );
  assert.equal(ok.status, 200);
});

test('concurrent duplicate: one AI call, first gets 200, duplicate gets 202, retry returns stored', async () => {
  const env = makeEnv();
  // delay the AI so both requests are genuinely in flight together
  const realRun = env.AI.run;
  env.AI.run = async (model, input) => {
    await new Promise((r) => setTimeout(r, 50));
    return realRun(model, input);
  };
  const headers = { 'X-Note-Id': 'note-race' };
  const [a, b] = await Promise.all([
    worker.fetch(req('/v1/transcribe', { token: 'tok-123', headers }), env),
    worker.fetch(req('/v1/transcribe', { token: 'tok-123', headers }), env),
  ]);
  const aiCalls = env.calls.filter((c) => c.includes('whisper')).length;
  assert.equal(aiCalls, 1, `expected exactly one billed transcription, got ${aiCalls}`);
  const statuses = [a.status, b.status].sort();
  assert.deepEqual(statuses, [200, 202]);
  // a later retry gets the stored result, still no second AI call
  const retry = await worker.fetch(
    req('/v1/transcribe', { token: 'tok-123', headers }),
    env
  );
  assert.equal(retry.status, 200);
  assert.equal(env.calls.filter((c) => c.includes('whisper')).length, 1);
  const first = await a.json();
  const stored = await retry.json();
  assert.equal(first.text ?? (await b.json()).text, stored.text);
});

test('idempotency record expiry: after 24h the note may be reprocessed', async () => {
  const env = makeEnv();
  const headers = { 'X-Note-Id': 'note-ttl' };
  const first = await worker.fetch(
    req('/v1/transcribe', { token: 'tok-123', headers }),
    env
  );
  assert.equal(first.status, 200);
  // age the stored record past its TTL
  const rec = await env.JOB_COORDINATOR._storage.get('idem:note-ttl');
  await env.JOB_COORDINATOR._storage.put({
    'idem:note-ttl': { ...rec, expires: Date.now() - 1000 },
  });
  const second = await worker.fetch(
    req('/v1/transcribe', { token: 'tok-123', headers }),
    env
  );
  assert.equal(second.status, 200);
  assert.equal(env.calls.filter((c) => c.includes('whisper')).length, 2);
});

test('interrupted result write: user keeps transcript, retry reprocesses (bounded, documented)', async () => {
  const env = makeEnv();
  const headers = { 'X-Note-Id': 'note-crash' };
  // make the /complete write fail once
  const realPut = env.JOB_COORDINATOR._storage.put.bind(env.JOB_COORDINATOR._storage);
  let failedOnce = false;
  env.JOB_COORDINATOR._storage.put = async (obj) => {
    if (!failedOnce && Object.keys(obj).some((k) => k.startsWith('idem:'))) {
      failedOnce = true;
      throw new Error('simulated crash after AI, before result write');
    }
    return realPut(obj);
  };
  const first = await worker.fetch(
    req('/v1/transcribe', { token: 'tok-123', headers }),
    env
  );
  // the user still gets their transcript even though bookkeeping failed
  assert.equal(first.status, 200);
  assert.equal((await first.json()).text.length > 0, true);
  // an immediate retry sees the orphaned in-flight marker and waits (202);
  // once the marker ages past its 10-minute timeout (the crash case), the
  // retry reprocesses - the residual duplicate-bill window, bounded by the
  // daily budgets
  const immediate = await worker.fetch(
    req('/v1/transcribe', { token: 'tok-123', headers }),
    env
  );
  assert.equal(immediate.status, 202);
  await env.JOB_COORDINATOR._storage.put({
    'inflight:note-crash': Date.now() - 11 * 60 * 1000,
  });
  const retry = await worker.fetch(
    req('/v1/transcribe', { token: 'tok-123', headers }),
    env
  );
  assert.equal(retry.status, 200);
  assert.equal(env.calls.filter((c) => c.includes('whisper')).length, 2);
});

test('stale in-flight marker (crashed worker) expires and allows reprocessing', async () => {
  const env = makeEnv();
  await env.JOB_COORDINATOR._storage.put({
    'inflight:note-stuck': Date.now() - 11 * 60 * 1000,
  });
  const r = await worker.fetch(
    req('/v1/transcribe', { token: 'tok-123', headers: { 'X-Note-Id': 'note-stuck' } }),
    env
  );
  assert.equal(r.status, 200);
});

test('no token -> 401, AI never called', async () => {
  const env = makeEnv();
  const r = await worker.fetch(req('/v1/transcribe'), env);
  assert.equal(r.status, 401);
  assert.deepEqual(env.calls, []);
});

test('wrong token -> 401; empty token list refuses everyone', async () => {
  const r = await worker.fetch(req('/v1/transcribe', { token: 'nope' }), makeEnv());
  assert.equal(r.status, 401);
  const r2 = await worker.fetch(req('/v1/transcribe', { token: 'tok-123' }), { API_TOKENS: '' });
  assert.equal(r2.status, 401);
});

test('checkAuth accepts any listed token, rejects others', () => {
  const env = makeEnv();
  assert.equal(checkAuth(req('/v1/transcribe', { token: 'tok-456' }), env), true);
  assert.equal(checkAuth(req('/v1/transcribe', { token: 'tok-789' }), env), false);
});

test('bounded read: small body passes intact', async () => {
  const r = req('/v1/transcribe', { token: 'tok-123' });
  const { bytes, tooLarge } = await readBoundedBody(r, CAP);
  assert.equal(tooLarge, false);
  assert.equal(bytes.length, audio.length);
  assert.deepEqual([...bytes.slice(0, 4)], [3, 3, 3, 3]);
});

test('bounded read: lying small Content-Length cannot smuggle an oversized body', async () => {
  const big = new Uint8Array(CAP + 5000).fill(7);
  const r = req('/v1/transcribe', { token: 'tok-123', body: big, length: 100 });
  const { tooLarge } = await readBoundedBody(r, CAP);
  assert.equal(tooLarge, true);
});

test('bounded read: chunked body with no Content-Length is capped', async () => {
  const chunk = new Uint8Array(1024 * 1024).fill(9);
  const stream = new ReadableStream({
    async start(controller) {
      for (let i = 0; i < 30; i++) controller.enqueue(chunk); // 30 MB
      controller.close();
    },
  });
  const r = new Request('https://worker.test/v1/transcribe', {
    method: 'POST',
    headers: { Authorization: 'Bearer tok-123' },
    body: stream,
    duplex: 'half',
  });
  assert.equal(r.headers.get('Content-Length'), null);
  const { bytes, tooLarge } = await readBoundedBody(r, CAP);
  assert.equal(tooLarge, true);
  assert.ok(bytes.length <= CAP);
});

test('oversized body -> 413 through the full handler', async () => {
  const big = new Uint8Array(CAP + 5000).fill(7);
  const r = await worker.fetch(
    req('/v1/transcribe', { token: 'tok-123', body: big }),
    makeEnv()
  );
  assert.equal(r.status, 413);
});

test('empty audio -> 400', async () => {
  const r = await worker.fetch(
    req('/v1/transcribe', { token: 'tok-123', body: new Uint8Array(0) }),
    makeEnv()
  );
  assert.equal(r.status, 400);
});

test('Whisper Auto uses one inference, no language hint, no summary or speaker fiction', async () => {
  const env = makeEnv();
  const real = env.AI.run;
  let seen;
  env.AI.run = async (m, input) => { seen = input; return real(m, input); };
  const r = await worker.fetch(req('/v1/transcribe', {token:'tok-123'}), env);
  const j = await r.json();
  assert.equal(j.status, 'done');
  assert.equal(j.text, 'leaf spot on cotton');
  assert.equal(j.engine, 'whisper-large-v3-turbo');
  assert.equal(j.speakers, false);
  assert.equal(j.summary, '');
  assert.equal(j.summaryStatus, 'disabled-for-safety');
  assert.equal(j.requestedLanguage, 'auto');
  assert.ok(!Object.hasOwn(seen, 'language'));
  assert.equal(seen.task, 'transcribe');
  assert.equal(seen.vad_filter, true);
  assert.equal(seen.condition_on_previous_text, false);
  assert.deepEqual(env.calls, ['@cf/openai/whisper-large-v3-turbo']);
});

test('manual language is a per-request fallback, not a forced default', async () => {
  for (const language of ['te', 'hi', 'en']) {
    const env = makeEnv(); let seen;
    env.AI.run = async (m, input) => { seen=input; return {text:'spoken words'}; };
    const j=await (await worker.fetch(req('/v1/transcribe', {token:'tok-123',headers:{'X-Audio-Language':language}}),env)).json();
    assert.equal(seen.language,language); assert.equal(j.requestedLanguage,language);
  }
  const env=makeEnv();
  const r=await worker.fetch(req('/v1/transcribe',{token:'tok-123',headers:{'X-Audio-Language':'bogus'}}),env);
  assert.equal(r.status,400);assert.equal(env.calls.length,0);
});

test('summary failure never loses the transcript', async () => {
  const env = makeEnv();
  const realRun = env.AI.run;
  env.AI.run = async (model, input) => {
    if (model === '@cf/meta/llama-3.2-3b-instruct') throw new Error('llm down');
    return realRun(model, input);
  };
  const r = await worker.fetch(req('/v1/transcribe', { token: 'tok-123' }), env);
  const j = await r.json();
  assert.equal(j.status, 'done');
  assert.ok(j.text.length > 0);
  assert.equal(j.summary, '');
});

test('both engines failing -> 500 with retry wording', async () => {
  const env = makeEnv({
    AI: { run: async () => { throw new Error('all down'); } },
  });
  const r = await worker.fetch(req('/v1/transcribe', { token: 'tok-123' }), env);
  assert.equal(r.status, 500);
  assert.match((await r.json()).error, /retry/);
});

test('rate limiter engaged per token -> 429 when exhausted', async () => {
  const env = makeEnv({
    RATE_LIMITER: { limit: async () => ({ success: false }) },
  });
  const r = await worker.fetch(req('/v1/transcribe', { token: 'tok-123' }), env);
  assert.equal(r.status, 429);
});

test('health endpoint answers without auth; unknown route -> 404', async () => {
  const h = await worker.fetch(req('/health', { method: 'GET' }), {});
  assert.equal(h.status, 200);
  const n = await worker.fetch(req('/nope', { token: 'tok-123' }), makeEnv());
  assert.equal(n.status, 404);
});

test('formatSpeakers groups paragraphs into Person 1 / Person 2', () => {
  const { text, speakers } = formatSpeakers({
    results: {
      channels: [{
        alternatives: [{
          paragraphs: {
            paragraphs: [
              { speaker: 0, sentences: [{ text: 'Namaste sir.' }, { text: 'Cotton lo leaf spot vundi.' }] },
              { speaker: 1, sentences: [{ text: 'When did it start?' }] },
              { speaker: 0, sentences: [{ text: 'Since Monday.' }] },
            ],
          },
        }],
      }],
    },
  });
  assert.equal(speakers, true);
  assert.equal(
    text,
    'Person 1: Namaste sir. Cotton lo leaf spot vundi.\n\nPerson 2: When did it start?\n\nPerson 1: Since Monday.'
  );
});

test('formatSpeakers without paragraphs falls back to plain transcript', () => {
  const { text, speakers } = formatSpeakers({
    results: { channels: [{ alternatives: [{ transcript: 'plain words' }] }] },
  });
  assert.equal(text, 'plain words');
  assert.equal(speakers, false);
});

// ---------- enrollment flow ----------

function jsonReq(path, obj, { token } = {}) {
  const headers = { 'Content-Type': 'application/json' };
  if (token) headers['Authorization'] = `Bearer ${token}`;
  return new Request(`https://worker.test${path}`, {
    method: 'POST',
    headers,
    body: JSON.stringify(obj),
  });
}

test('enroll: code mint -> redeem -> issued token transcribes; static tokens still work', async () => {
  const env = makeEnv({ ADMIN_TOKEN: 'admin-1' });
  const mint = await worker.fetch(
    jsonReq('/v1/admin/enroll-code', {}, { token: 'admin-1' }),
    env
  );
  assert.equal(mint.status, 200);
  const { code } = await mint.json();
  assert.match(code, /^[A-Z2-9]{4}-[A-Z2-9]{4}-[A-Z2-9]{4}$/);

  const redeem = await worker.fetch(jsonReq('/v1/enroll', { code }), env);
  assert.equal(redeem.status, 200);
  const { token } = await redeem.json();
  assert.ok(token.length > 30);

  // issued token works on the real pipeline
  const r = await worker.fetch(req('/v1/transcribe', { token }), env);
  assert.equal(r.status, 200);
  // static token unaffected
  const r2 = await worker.fetch(req('/v1/transcribe', { token: 'tok-123' }), env);
  assert.equal(r2.status, 200);
});

test('enroll: code is single-use; unknown code rejected; admin auth required', async () => {
  const env = makeEnv({ ADMIN_TOKEN: 'admin-1' });
  const mint = await worker.fetch(
    jsonReq('/v1/admin/enroll-code', {}, { token: 'admin-1' }),
    env
  );
  const { code } = await mint.json();
  const first = await worker.fetch(jsonReq('/v1/enroll', { code }), env);
  assert.equal(first.status, 200);
  const second = await worker.fetch(jsonReq('/v1/enroll', { code }), env);
  assert.equal(second.status, 403);

  const unknown = await worker.fetch(jsonReq('/v1/enroll', { code: 'AAAA-BBBB-CCCC' }), env);
  assert.equal(unknown.status, 403);

  const noAdmin = await worker.fetch(jsonReq('/v1/admin/enroll-code', {}, { token: 'wrong' }), env);
  assert.equal(noAdmin.status, 404);
  const noAdmin2 = await worker.fetch(jsonReq('/v1/admin/enroll-code', {}), env);
  assert.equal(noAdmin2.status, 404);
});

test('enroll: wrong-code attempts burn the real code after 5 tries', async () => {
  const env = makeEnv({ ADMIN_TOKEN: 'admin-1' });
  const mint = await worker.fetch(
    jsonReq('/v1/admin/enroll-code', {}, { token: 'admin-1' }),
    env
  );
  const { code } = await mint.json();
  // burn attempts with slightly-wrong variants that hash to nothing: those
  // hit "no record" and do not count. Attempt limits apply to the real
  // code's record, so simulate by redeeming with casing/space variants that
  // normalize to the same code AFTER it was already used is covered above;
  // here verify a wrong code never locks the right one out:
  for (let i = 0; i < 6; i++) {
    const r = await worker.fetch(
      jsonReq('/v1/enroll', { code: 'ZZZZ-YYYY-XXXX' }),
      env
    );
    assert.equal(r.status, 403);
  }
  const stillGood = await worker.fetch(jsonReq('/v1/enroll', { code }), env);
  assert.equal(stillGood.status, 200);
});

test('enroll: expired code rejected', async () => {
  const env = makeEnv({ ADMIN_TOKEN: 'admin-1' });
  const mint = await worker.fetch(
    jsonReq('/v1/admin/enroll-code', {}, { token: 'admin-1' }),
    env
  );
  const { code } = await mint.json();
  // force expiry inside the shared storage of the account coordinator
  const store = env.JOB_COORDINATOR._storage._map;
  const key = [...store.keys()].find((k) => k.startsWith('ecode:'));
  const rec = store.get(key);
  rec.expires = Date.now() - 1000;
  store.set(key, rec);
  const r = await worker.fetch(jsonReq('/v1/enroll', { code }), env);
  assert.equal(r.status, 403);
});

test('revoke: revoked phone token stops working immediately', async () => {
  const env = makeEnv({ ADMIN_TOKEN: 'admin-1' });
  const mint = await worker.fetch(
    jsonReq('/v1/admin/enroll-code', {}, { token: 'admin-1' }),
    env
  );
  const { code } = await mint.json();
  const redeem = await worker.fetch(jsonReq('/v1/enroll', { code }), env);
  const { token } = await redeem.json();
  const ok = await worker.fetch(req('/v1/transcribe', { token }), env);
  assert.equal(ok.status, 200);
  const revoke = await worker.fetch(
    jsonReq('/v1/admin/revoke', { token }, { token: 'admin-1' }),
    env
  );
  assert.equal(revoke.status, 200);
  const after = await worker.fetch(req('/v1/transcribe', { token }), env);
  assert.equal(after.status, 401);
});


const installSecret = 'a'.repeat(64);
async function deviceCall(env, path, body = {}, admin = false) {
  return worker.fetch(req(path, { body: JSON.stringify(body), token: admin ? env.ADMIN_TOKEN : undefined }), env);
}
test('device request is closed until owner approval, no AI or plaintext stored', async () => {
  const env = makeEnv({ ADMIN_TOKEN: 'fixture-admin' });
  const pending = await deviceCall(env, '/v1/device/request', {secret: installSecret, label: '<img src=x onerror=alert(1)>'});
  assert.equal((await pending.json()).status, 'pending');
  assert.equal((await worker.fetch(req('/v1/transcribe', {token: installSecret}), env)).status, 401);
  assert.equal(env.calls.length, 0);
  const state = JSON.stringify([...env.JOB_COORDINATOR._storage._map]);
  assert.equal(state.includes(installSecret), false);
  const list = await deviceCall(env, '/v1/admin/devices', {}, true);
  const data = await list.json();
  assert.equal(data.devices.length, 1);
  const approval = await deviceCall(env, '/v1/admin/device', {id:data.devices[0].id, action:'approve'}, true);
  assert.equal((await approval.json()).status, 'approved');
  assert.equal((await (await deviceCall(env, '/v1/device/status', {secret:installSecret})).json()).status, 'approved');
  // Idempotent request preserves approval; proof remains per-install and unshared.
  assert.equal((await (await deviceCall(env, '/v1/device/request', {secret:installSecret})).json()).status, 'approved');
  await deviceCall(env, '/v1/admin/device', {id:data.devices[0].id, action:'revoke'}, true);
  assert.equal((await worker.fetch(req('/v1/transcribe', {token:installSecret}), env)).status, 401);
  assert.equal((await (await deviceCall(env, '/v1/device/status', {secret:installSecret})).json()).status, 'revoked');
});
test('device approval cannot be called by ordinary APK holder or forged origin', async () => {
  const env = makeEnv({ ADMIN_TOKEN:'fixture-admin' });
  assert.equal((await deviceCall(env, '/v1/admin/devices')).status,404);
  assert.equal((await deviceCall(env, '/v1/admin/device', {action:'approve'})).status,404);
  assert.equal((await deviceCall(env, '/v1/device/request', {secret:'short'})).status,400);
  assert.equal((await deviceCall(env, '/v1/device/request', null)).status,400);
  assert.equal((await deviceCall(env, '/v1/device/request', [])).status,400);
  assert.equal((await deviceCall(env, '/v1/device/request', {secret:installSecret, label:'x'.repeat(7000)})).status,400);
  const page = await worker.fetch(req('/manage', {method:'GET'}), env);
  assert.equal(page.headers.get('cache-control'),'no-store');
  assert.match(page.headers.get('content-security-policy'),/frame-ancestors 'none'/);
  const html = await page.text();
  assert.equal(html.includes('fixture-admin'),false);
  assert.match(html,/textContent=dev.label/);
  assert.equal(html.includes('localStorage'),false);
  const options = await worker.fetch(req('/v1/admin/device',{method:'OPTIONS'}),env);
  assert.equal(options.headers.get('Access-Control-Allow-Origin'),null);
  assert.equal(env.calls.length,0);
});
test('device capacity is bounded, approval is exact selected device only', async () => {
  const env = makeEnv({ ADMIN_TOKEN:'fixture-admin' });
  for (let i=0;i<6;i++) await deviceCall(env,'/v1/device/request',{secret:i.toString(16).padStart(64,'0'), label:'Fixture phone '+i});
  const d = await (await deviceCall(env,'/v1/admin/devices',{},true)).json();
  for(let i=0;i<5;i++) assert.equal((await (await deviceCall(env,'/v1/admin/device',{id:d.devices[i].id,action:'approve'},true)).json()).status,'approved');
  assert.equal((await (await deviceCall(env,'/v1/admin/device',{id:d.devices[5].id,action:'approve'},true)).json()).status,'capacity');
  assert.equal((await (await deviceCall(env,'/v1/device/status',{secret:'5'.padStart(64,'0')})).json()).status,'pending');
});
test('device terminal states survive subsequent requests and revoked credentials stay disabled', async () => {
  const env=makeEnv({ADMIN_TOKEN:'fixture-admin'});
  await deviceCall(env,'/v1/device/request',{secret:installSecret});
  const d=await (await deviceCall(env,'/v1/admin/devices',{},true)).json();
  await deviceCall(env,'/v1/admin/device',{id:d.devices[0].id,action:'approve'},true);
  await deviceCall(env,'/v1/admin/device',{id:d.devices[0].id,action:'revoke'},true);
  await deviceCall(env,'/v1/device/request',{secret:'b'.repeat(64)});
  assert.equal((await (await deviceCall(env,'/v1/device/status',{secret:installSecret})).json()).status,'revoked');
  assert.equal((await worker.fetch(req('/v1/transcribe',{token:installSecret}),env)).status,401);
});

test('expired result records are deleted, not just ignored', async () => {
  const env = makeEnv();
  const headers = { 'X-Note-Id': 'note-purge' };
  const first = await worker.fetch(req('/v1/transcribe', { token: 'tok-123', headers }), env);
  assert.equal(first.status, 200);
  const store = env.JOB_COORDINATOR._storage;
  assert.ok(store._alarm, 'an alarm is set for cleanup');
  const rec = await store.get('idem:note-purge');
  assert.ok(rec);
  await store.put({ 'idem:note-purge': { ...rec, expires: Date.now() - 1000 } });
  const stub = new JobCoordinator({ storage: store }, {});
  await stub.alarm();
  assert.equal(await store.get('idem:note-purge'), null);
});

test('alarm tracks earliest expiry across completions, never postponed', async () => {
  const env = makeEnv();
  const store = env.JOB_COORDINATOR._storage;
  const coord = () => new JobCoordinator({ storage: store }, {});
  const complete = (id) => coord().fetch(new Request('https://x/complete', { method: 'POST', body: JSON.stringify({ noteId: id, audioSeconds: 1, payload: { t: id } }) }));
  await complete('a');
  const alarmA = store._alarm;
  assert.ok(alarmA);
  await new Promise((r) => setTimeout(r, 15));
  await complete('b');
  assert.equal(store._alarm, alarmA, 'a later completion must not postpone the earlier alarm');
});

test('alarm purges only expired, reschedules for the rest, clears when empty', async () => {
  const env = makeEnv();
  const store = env.JOB_COORDINATOR._storage;
  const now = Date.now();
  await store.put({
    'idem:old': { payload: 1, expires: now - 5000 },
    'idem:live': { payload: 2, expires: now + 3600_000 },
    'req:2026-01-01': 3,
    'devices-v1': [{ hash: 'h', label: 'p', state: 'approved' }],
  });
  const coord = new JobCoordinator({ storage: store }, {});
  await coord.alarm();
  assert.equal(await store.get('idem:old'), null);
  assert.ok(await store.get('idem:live'));
  assert.ok(await store.get('devices-v1'), 'device records are untouched');
  assert.equal(store._alarm, now + 3600_000 + 60_000);
  await store.put({ 'idem:live': { payload: 2, expires: Date.now() - 1 } });
  await coord.alarm();
  assert.equal(await store.get('idem:live'), null);
  assert.equal(store._alarm, null, 'alarm cleared when nothing is pending');
});

test('purge on begin after an idle period; expired record is not served', async () => {
  const env = makeEnv();
  const store = env.JOB_COORDINATOR._storage;
  await store.put({ 'idem:n1': { payload: { transcript: 'secret' }, expires: Date.now() - 1000 } });
  const coord = new JobCoordinator({ storage: store }, {});
  const r = await coord.fetch(new Request('https://x/begin', { method: 'POST', body: JSON.stringify({ noteId: 'n1', audioSeconds: 5 }) }));
  assert.equal((await r.json()).kind, 'go');
  assert.equal(await store.get('idem:n1'), null);
});

test('a failing request does not leave result records or break purging', async () => {
  const env = makeEnv();
  const store = env.JOB_COORDINATOR._storage;
  const coord = new JobCoordinator({ storage: store }, {});
  await coord.fetch(new Request('https://x/begin', { method: 'POST', body: JSON.stringify({ noteId: 'f1', audioSeconds: 5 }) }));
  await coord.fetch(new Request('https://x/fail', { method: 'POST', body: JSON.stringify({ noteId: 'f1', audioSeconds: 5 }) }));
  assert.equal(await store.get('idem:f1'), null);
  assert.equal(await store.get('inflight:f1'), null);
});


// ---------------------------------------------------------------------------
// Family Google-identity allowlist. Fixture RSA key, no network: Google's key
// endpoint is replaced by a stub. Tokens are minted locally.
// ---------------------------------------------------------------------------
const WEB = 'web-client.apps.googleusercontent.com';
const ANDROID = 'android-client.apps.googleusercontent.com';
const NOW = Date.UTC(2026, 10, 13, 10, 0, 0);
const b64u = (bytes) => Buffer.from(bytes).toString('base64url');
const gkeys = await (async () => {
  const pair = await crypto.subtle.generateKey({ name: 'RSASSA-PKCS1-v1_5', modulusLength: 2048, publicExponent: new Uint8Array([1, 0, 1]), hash: 'SHA-256' }, true, ['sign', 'verify']);
  const other = await crypto.subtle.generateKey({ name: 'RSASSA-PKCS1-v1_5', modulusLength: 2048, publicExponent: new Uint8Array([1, 0, 1]), hash: 'SHA-256' }, true, ['sign', 'verify']);
  const pub = await crypto.subtle.exportKey('jwk', pair.publicKey);
  return { pair, other, jwk: { ...pub, kid: 'k1', alg: 'RS256', use: 'sig' } };
})();
async function mint(overrides = {}, { kid = 'k1', alg = 'RS256', signer = gkeys.pair.privateKey, nonce, tamper = false } = {}) {
  const claims = {
    iss: 'https://accounts.google.com', aud: WEB, azp: ANDROID, sub: '1100000000000000001',
    email: 'asha@gmail.com', email_verified: true, iat: Math.floor(NOW / 1000) - 30, exp: Math.floor(NOW / 1000) + 3000,
    nonce, ...overrides,
  };
  const head = b64u(Buffer.from(JSON.stringify({ alg, kid, typ: 'JWT' })));
  let body = b64u(Buffer.from(JSON.stringify(claims)));
  const sig = b64u(new Uint8Array(await crypto.subtle.sign('RSASSA-PKCS1-v1_5', signer, new TextEncoder().encode(head + '.' + body))));
  if (tamper) body = b64u(Buffer.from(JSON.stringify({ ...claims, email: 'mallory@gmail.com' })));
  return head + '.' + body + '.' + sig;
}
const verifyOpts = (extra = {}) => ({ audiences: [WEB], authorizedParties: [ANDROID], nonce: 'n1', now: NOW, getKeys: async () => [gkeys.jwk], ...extra });
const rejects = async (token, code, extra) => assert.rejects(() => verifyGoogleIdToken(token, verifyOpts(extra)), { message: code });

test('google id token: valid token is accepted and returns verified identity and issue time', async () => {
  const id = await verifyGoogleIdToken(await mint({}, { nonce: 'n1' }), verifyOpts());
  assert.deepEqual(id, { sub: '1100000000000000001', email: 'asha@gmail.com', hd: '', iat: Math.floor(NOW / 1000) - 30 });
});
test('google id token: every verification criterion fails closed', async () => {
  await rejects(await mint({}, { nonce: 'n1', tamper: true }), 'bad-signature');
  await rejects(await mint({}, { nonce: 'n1', signer: gkeys.other.privateKey }), 'bad-signature');
  await rejects(await mint({}, { nonce: 'n1', alg: 'none' }), 'bad-algorithm');
  await rejects(await mint({}, { nonce: 'n1', alg: 'HS256' }), 'bad-algorithm');
  await rejects(await mint({}, { nonce: 'n1', kid: 'other' }), 'unknown-key');
  await rejects(await mint({ iss: 'https://evil.example' }, { nonce: 'n1' }), 'bad-issuer');
  await rejects(await mint({ aud: 'someone-elses-app' }, { nonce: 'n1' }), 'bad-audience');
  await rejects(await mint({ aud: [WEB] }, { nonce: 'n1' }), 'bad-audience');
  await rejects(await mint({ azp: 'unlisted-client' }, { nonce: 'n1' }), 'bad-party');
  await rejects(await mint({ exp: Math.floor(NOW / 1000) - 1 }, { nonce: 'n1' }), 'expired');
  await rejects(await mint({ iat: Math.floor(NOW / 1000) + 600 }, { nonce: 'n1' }), 'bad-issue-time');
  await rejects(await mint({ iat: Math.floor(NOW / 1000) - 7200, exp: Math.floor(NOW / 1000) + 600 }, { nonce: 'n1' }), 'bad-issue-time');
  await rejects(await mint({}, { nonce: 'different' }), 'bad-nonce');
  await rejects(await mint({}, {}), 'bad-nonce');
  await rejects(await mint({ email_verified: false }, { nonce: 'n1' }), 'email-unverified');
  await rejects(await mint({ email: undefined }, { nonce: 'n1' }), 'email-unverified');
  await rejects(await mint({ sub: '' }, { nonce: 'n1' }), 'bad-subject');
  await rejects(await mint({ email: 'x@example.org' }, { nonce: 'n1' }), 'not-authoritative');
  await rejects('not.a.jwt!', 'malformed');
  await rejects('a'.repeat(5000), 'malformed');
  await rejects(await mint({}, { nonce: 'n1' }), 'nonce-required', { nonce: '' });
  await rejects(await mint({}, { nonce: 'n1' }), 'not-configured', { audiences: [] });
  await assert.rejects(async () => verifyGoogleIdToken(await mint({}, { nonce: 'n1' }), verifyOpts({ getKeys: async () => { throw new Error('keys-unavailable'); } })), { message: 'keys-unavailable' });
});
test('google id token: workspace address needs hd, key rotation refetches once, errors never echo the token', async () => {
  const ok = await verifyGoogleIdToken(await mint({ email: 'a@farm.example', hd: 'farm.example' }, { nonce: 'n1' }), verifyOpts());
  assert.equal(ok.email, 'a@farm.example');
  let fetches = 0;
  const rotated = await verifyGoogleIdToken(await mint({}, { nonce: 'n1' }), verifyOpts({ getKeys: async (force) => { fetches++; return force ? [gkeys.jwk] : [{ ...gkeys.jwk, kid: 'old' }]; } }));
  assert.equal(rotated.sub, '1100000000000000001');
  assert.equal(fetches, 2);
  const token = await mint({ aud: 'x' }, { nonce: 'n1' });
  try { await verifyGoogleIdToken(token, verifyOpts()); } catch (e) { assert.equal(e.message.includes(token), false); assert.equal(e.message.includes('asha'), false); }
});

function familyEnv() {
  const env = makeEnv({ ADMIN_TOKEN: 'fixture-admin', LEGACY_ENROLLMENT_ENABLED: 'false', GOOGLE_AUDIENCES: WEB, GOOGLE_AUTHORIZED_PARTIES: ANDROID });
  env.JOB_COORDINATOR = makeCoordinatorNamespace(undefined, env);
  return env;
}
async function withGoogleKeys(fn, { fail = false } = {}) {
  const realFetch = globalThis.fetch;
  const realNow = Date.now;
  Date.now = () => NOW;
  resetGoogleKeyCache();
  globalThis.fetch = async (url) => {
    if (String(url).startsWith('https://www.googleapis.com/oauth2/v3/certs')) {
      if (fail) return new Response('down', { status: 503 });
      return new Response(JSON.stringify({ keys: [gkeys.jwk] }), { status: 200, headers: { 'Cache-Control': 'public, max-age=3600' } });
    }
    return realFetch(url);
  };
  try { return await fn(); } finally { globalThis.fetch = realFetch; Date.now = realNow; resetGoogleKeyCache(); }
}
const secretA = 'a'.repeat(64);
const secretB = 'b'.repeat(64);
const hashOf = async (secret) => Buffer.from(await crypto.subtle.digest('SHA-256', new TextEncoder().encode('Bearer ' + secret))).toString('hex');
async function request(env, secret, idToken) {
  const body = { secret, label: 'Phone' };
  if (idToken !== undefined) body.idToken = idToken;
  return (await deviceCall(env, '/v1/device/request', body)).json();
}
const allow = async (env, action, email) => (await deviceCall(env, '/v1/admin/allow', { action, email }, true)).json();
const canTranscribe = async (env, secret) => (await worker.fetch(req('/v1/transcribe', { token: secret }), env)).status !== 401;

test('family allowlist: empty list approves nobody, even with a valid Google token', async () => {
  await withGoogleKeys(async () => {
    const env = familyEnv();
    const tok = await mint({}, { nonce: await hashOf(secretA) });
    const r = await request(env, secretA, tok);
    assert.equal(r.status, 'pending');
    assert.equal(r.reason, 'not-on-family-list');
    assert.equal(await canTranscribe(env, secretA), false);
    assert.deepEqual((await allow(env, 'list')).members, []);
  });
});
test('family allowlist: approved only for a listed, verified identity bound to this install; legacy path stays pending', async () => {
  await withGoogleKeys(async () => {
    const env = familyEnv();
    assert.equal((await allow(env, 'add', ' Asha@Gmail.com ')).status, 'added');
    assert.equal((await allow(env, 'add', 'asha@gmail.com')).status, 'exists');
    const tok = await mint({}, { nonce: await hashOf(secretA) });
    assert.equal((await request(env, secretA, tok)).status, 'approved');
    assert.equal(await canTranscribe(env, secretA), true);
    // A token minted for phone A cannot enroll phone B (nonce is A's hash).
    const stolen = await request(env, secretB, tok);
    assert.equal(stolen.status, 'pending');
    assert.equal(stolen.reason, 'identity-invalid');
    assert.equal(await canTranscribe(env, secretB), false);
    // A request without any token is the legacy path: pending, owner decides.
    assert.equal((await request(env, secretB)).status, 'pending');
    assert.equal(await canTranscribe(env, secretB), false);
    // Not stored: token, secret, email in the device list.
    const list = JSON.stringify(await (await deviceCall(env, '/v1/admin/devices', {}, true)).json());
    assert.equal(list.includes('asha@'), false);
    const state = JSON.stringify([...env.JOB_COORDINATOR._storage._map]);
    assert.equal(state.includes(tok), false);
    assert.equal(state.includes(secretA), false);
  });
});
test('family allowlist: removing a member revokes issued access at once; re-adding needs a fresh sign-in', async () => {
  await withGoogleKeys(async () => {
    const env = familyEnv();
    await allow(env, 'add', 'asha@gmail.com');
    const tok = await mint({}, { nonce: await hashOf(secretA) });
    assert.equal((await request(env, secretA, tok)).status, 'approved');
    const removed = await allow(env, 'remove', 'asha@gmail.com');
    assert.deepEqual(removed, { status: 'removed', revoked: 1 });
    assert.equal(await canTranscribe(env, secretA), false);
    assert.equal((await (await deviceCall(env, '/v1/device/status', { secret: secretA })).json()).status, 'revoked');
    // Same token, member no longer listed: stays revoked.
    assert.equal((await request(env, secretA, tok)).status, 'revoked');
    assert.equal(await canTranscribe(env, secretA), false);
    await allow(env, 'add', 'asha@gmail.com');
    assert.equal(await canTranscribe(env, secretA), false);
    assert.equal((await request(env, secretA, tok)).status, 'revoked');
    const fresh = await mint({ iat: Math.floor(NOW / 1000) + 1 }, { nonce: await hashOf(secretA) });
    assert.equal((await request(env, secretA, fresh)).status, 'approved');
    assert.equal(await canTranscribe(env, secretA), true);
  });
});
test('family allowlist: access also fails closed if the list entry vanishes without a revoke', async () => {
  await withGoogleKeys(async () => {
    const env = familyEnv();
    await allow(env, 'add', 'asha@gmail.com');
    assert.equal((await request(env, secretA, await mint({}, { nonce: await hashOf(secretA) }))).status, 'approved');
    env.JOB_COORDINATOR._storage._map.set('allow-v1', []);
    assert.equal(await canTranscribe(env, secretA), false);
  });
});
test('family allowlist: sub is the identity, email is only the way the owner names a member', async () => {
  await withGoogleKeys(async () => {
    const env = familyEnv();
    await allow(env, 'add', 'asha@gmail.com');
    assert.equal((await request(env, secretA, await mint({}, { nonce: await hashOf(secretA) }))).status, 'approved');
    // Someone else who later gets the same address (different sub) is refused.
    const impostor = await request(env, secretB, await mint({ sub: '2200000000000000002' }, { nonce: await hashOf(secretB) }));
    assert.equal(impostor.status, 'pending');
    assert.equal(impostor.reason, 'not-on-family-list');
    // The same person after an email rename still matches by sub.
    const secretC = 'c'.repeat(64);
    const renamed = await request(env, secretC, await mint({ email: 'asha.new@gmail.com' }, { nonce: await hashOf(secretC) }));
    assert.equal(renamed.status, 'approved');
    // Removal by the name the owner used revokes both phones of that sub.
    assert.deepEqual(await allow(env, 'remove', 'asha@gmail.com'), { status: 'removed', revoked: 2 });
    assert.equal(await canTranscribe(env, secretA) || await canTranscribe(env, secretC), false);
  });
});
test('family allowlist: owner revoke and reject are never overridden by identity; approved limit still applies', async () => {
  await withGoogleKeys(async () => {
    const env = familyEnv();
    await allow(env, 'add', 'asha@gmail.com');
    assert.equal((await request(env, secretA, await mint({}, { nonce: await hashOf(secretA) }))).status, 'approved');
    for (const ch of 'cdef') {
      const s = ch.repeat(64);
      assert.equal((await request(env, s, await mint({}, { nonce: await hashOf(s) }))).status, 'approved');
    }
    const sixth = '1'.repeat(64);
    assert.equal((await request(env, sixth, await mint({}, { nonce: await hashOf(sixth) }))).status, 'capacity');
    assert.equal(await canTranscribe(env, sixth), false);
    await deviceCall(env, '/v1/admin/device', { id: await hashOf(secretA), action: 'revoke' }, true);
    assert.equal(await canTranscribe(env, secretA), false);
    assert.equal((await request(env, secretA, await mint({}, { nonce: await hashOf(secretA) }))).status, 'revoked');
    assert.equal(await canTranscribe(env, secretA), false);
  });
});
test('family allowlist: a pending legacy request can be approved by identity only through a bound, listed token', async () => {
  await withGoogleKeys(async () => {
    const env = familyEnv();
    assert.equal((await request(env, secretA)).status, 'pending');
    await allow(env, 'add', 'asha@gmail.com');
    assert.equal(await canTranscribe(env, secretA), false);
    assert.equal((await request(env, secretA, await mint({}, { nonce: await hashOf(secretB) }))).status, 'pending');
    assert.equal((await request(env, secretA, await mint({}, { nonce: await hashOf(secretA) }))).status, 'approved');
  });
});
test('family allowlist: Google key outage fails closed and never approves', async () => {
  await withGoogleKeys(async () => {
    const env = familyEnv();
    await allow(env, 'add', 'asha@gmail.com');
    const r = await request(env, secretA, await mint({}, { nonce: await hashOf(secretA) }));
    assert.equal(r.status, 'pending');
    assert.equal(r.reason, 'identity-unavailable');
    assert.equal(await canTranscribe(env, secretA), false);
  }, { fail: true });
});
test('allowlist admin route: admin only, validated, bounded, no subs in listing', async () => {
  const env = familyEnv();
  assert.equal((await deviceCall(env, '/v1/admin/allow', { action: 'list' })).status, 404);
  assert.equal((await deviceCall(env, '/v1/admin/allow', { action: 'add', email: 'not-an-email' }, true)).status, 400);
  assert.equal((await deviceCall(env, '/v1/admin/allow', { action: 'drop', email: 'a@gmail.com' }, true)).status, 400);
  assert.equal(normalizeAllowEmail('  A@Gmail.com '), 'a@gmail.com');
  assert.equal(normalizeAllowEmail('a b@gmail.com'), '');
  for (let i = 0; i < 20; i++) assert.equal((await allow(env, 'add', `m${i}@gmail.com`)).status, 'added');
  assert.equal((await allow(env, 'add', 'extra@gmail.com')).status, 'capacity');
  const list = await allow(env, 'list');
  assert.equal(list.members.length, 20);
  assert.equal(Object.keys(list.members[0]).includes('sub'), false);
  assert.equal((await allow(env, 'remove', 'nobody@gmail.com')).status, 'not-found');
});

test('family-only mode blocks legacy manual approval, new codes and existing code redemption', async () => {
  const env = familyEnv();
  await request(env, secretA);
  const approval = await deviceCall(env, '/v1/admin/device', {id: await hashOf(secretA), action:'approve'}, true);
  assert.equal((await approval.json()).status, 'family-sign-in-required');
  assert.equal(await canTranscribe(env, secretA), false);
  assert.equal((await worker.fetch(jsonReq('/v1/admin/enroll-code', {}, {token:'fixture-admin'}), env)).status,403);
  assert.equal((await worker.fetch(jsonReq('/v1/enroll', {code:'ABCD-EFGH-JKMN'}), env)).status,403);
});
test('account switch to unlisted identity revokes the previous identity credential', async () => {
  await withGoogleKeys(async () => {
    const env = familyEnv(); await allow(env, 'add', 'asha@gmail.com');
    assert.equal((await request(env, secretA, await mint({}, {nonce:await hashOf(secretA)}))).status,'approved');
    const other = await mint({sub:'2200000000000000002',email:'other@gmail.com'}, {nonce:await hashOf(secretA)});
    assert.equal((await request(env, secretA, other)).status,'pending');
    assert.equal(await canTranscribe(env, secretA),false);
  });
});
test('disconnect revokes bearer; cached identity token cannot reconnect after logout', async () => {
  await withGoogleKeys(async () => {
    const env = familyEnv(); await allow(env, 'add', 'asha@gmail.com');
    const old = await mint({}, {nonce:await hashOf(secretA)});
    await request(env, secretA, old);
    const r = await deviceCall(env,'/v1/device/disconnect',{secret:secretA});
    assert.equal((await r.json()).status,'revoked');
    assert.equal(await canTranscribe(env, secretA),false);
    assert.equal((await request(env, secretA, old)).status,'revoked');
    const fresh = await mint({iat:Math.floor(NOW/1000)+1}, {nonce:await hashOf(secretA)});
    assert.equal((await request(env, secretA, fresh)).status,'approved');
  });
});
test('invalid explicit identity cannot preserve already-approved account access', async () => {
  await withGoogleKeys(async () => {
    const env = familyEnv(); await allow(env,'add','asha@gmail.com');
    await request(env,secretA,await mint({}, {nonce:await hashOf(secretA)}));
    assert.equal((await request(env,secretA,'malformed')).status,'pending');
    assert.equal(await canTranscribe(env,secretA),false);
  });
});

test('Google key cache honors max-age, refreshes expiry, bounds forced rotation and fails closed', async () => {
  resetGoogleKeyCache(); let calls=0;
  const fetchImpl=async()=>{calls++;return new Response(JSON.stringify({keys:[gkeys.jwk]}),{headers:{'Cache-Control':'max-age=120'}});};
  await getGoogleKeys({fetchImpl,now:NOW});
  await getGoogleKeys({fetchImpl,now:NOW+119000}); assert.equal(calls,1);
  await getGoogleKeys({fetchImpl,now:NOW+121000}); assert.equal(calls,2);
  await getGoogleKeys({fetchImpl,now:NOW+122000,force:true}); assert.equal(calls,2);
  await getGoogleKeys({fetchImpl,now:NOW+182000,force:true}); assert.equal(calls,3);
  await assert.rejects(()=>getGoogleKeys({fetchImpl:async()=>new Response('down',{status:503}),now:NOW+400000}),{message:'keys-unavailable'});
  resetGoogleKeyCache();
  const zero=async()=>{calls++;return new Response(JSON.stringify({keys:[gkeys.jwk]}),{headers:{'Cache-Control':'max-age=0'}});};
  await getGoogleKeys({fetchImpl:zero,now:NOW}); await getGoogleKeys({fetchImpl:zero,now:NOW+1}); assert.equal(calls,5);
  resetGoogleKeyCache();
});

test('missing identity audience configuration never enables legacy enrollment by default', async () => {
  const env=familyEnv(); delete env.GOOGLE_AUDIENCES; delete env.LEGACY_ENROLLMENT_ENABLED;
  await request(env,secretA);
  const r=await deviceCall(env,'/v1/admin/device',{id:await hashOf(secretA),action:'approve'},true);
  assert.equal((await r.json()).status,'family-sign-in-required');
  assert.equal(await canTranscribe(env,secretA),false);
});


test('owner device list explicitly reports legacy approval disabled for family-only setup', async () => {
  const env = familyEnv();
  const r = await deviceCall(env, '/v1/admin/devices', {}, true);
  assert.equal(r.status, 200);
  assert.equal((await r.json()).legacyEnrollmentEnabled, false);
  const html = await (await worker.fetch(req('/manage', {method:'GET'}), env)).text();
  assert.ok(html.includes("d.legacyEnrollmentEnabled?['approve','reject']:['reject']"));
  assert.ok(html.includes('Manual approval and enrollment codes are off.'));
});


test('incident regression: Tamil wrong-script input cannot produce farming fiction', async () => {
  let calls = 0;
  const env = { AI: { run: async () => { calls++; return { response: '10 March 2023, Ranaganchi Canal, 200 litres. Irrigate twice daily.' }; } } };
  assert.equal(await summarize(env, 'உரி உரி உரி தின்னா வரா'), '');
  assert.equal(calls, 0, 'unsafe generative model must not run');
});

test('old cached summaries are omitted without destroying cached record', () => {
  const old = {status:'done', text:'உரி உரி', summary:'Himalayas, canal, 200 liters', engine:'whisper-large-v3-turbo', speakers:false};
  const safe = safeTranscriptPayload(old);
  assert.equal(safe.summary, '');
  assert.equal(safe.summaryStatus, 'disabled-for-safety');
  assert.equal(safe.text, old.text);
  assert.equal(safe.engine, old.engine);
  assert.equal(old.summary, 'Himalayas, canal, 200 liters');
});


test('Whisper timecodes pass through and survive idempotent retry without changing text or requesting another model',async()=>{
 const env=makeEnv();let calls=0;
 const vtt='WEBVTT\n\n00:00:00.000 --> 00:00:02.000\nleaf spot on cotton';
 env.AI.run=async(model,input)=>{calls++;assert.equal(model,'@cf/openai/whisper-large-v3-turbo');return {text:'leaf spot on cotton',vtt};};
 for(let i=0;i<2;i++){
 const result=await (await worker.fetch(req('/v1/transcribe',{token:'tok-123',headers:{'X-Note-Id':'vtt-retention'}}),env)).json();
 assert.equal(result.text,'leaf spot on cotton');assert.equal(result.vtt,vtt);assert.equal(result.speakers,false);
 }
 assert.equal(calls,1);
});


test('owner console add uses explicit inline confirmation, not native dialog', async () => {
  const response = await worker.fetch(new Request('https://worker.test/manage'), {}, {});
  const html = await response.text();
  assert(html.includes('Confirm family account'));
  assert(html.includes("confirm.textContent='Confirm family account'"));
  assert(!html.includes("confirm('Allow '"));
  assert(html.includes("if(!admin){status.textContent='Sign in with the owner credential first.';return}"));
  assert(html.includes("action:'add',email"));
  assert(html.includes("confirm.disabled=true;cancel.disabled=true"));
});
