# Field Notes transcription service (Cloudflare Worker)

The private cloud processor for the Field Notes app. The app uploads one
recording; the Worker returns the transcript plus a short summary. All
processing runs on Cloudflare Workers AI infrastructure (nova-3 is Deepgram's model hosted by Cloudflare; no separate vendor account or key needed). Retention and processing jurisdiction follow Cloudflare's own terms - we have not verified beyond their current docs:

- Transcription: Workers AI `@cf/deepgram/nova-3` with `diarize: true` and
  `detect_language: true` for Person 1 / Person 2 labels. These params come
  from Cloudflare's model docs and are NOT yet verified against the live
  model; on any failure the Worker falls back to
  `@cf/openai/whisper-large-v3-turbo` (one unlabeled transcript) and the
  answer honestly says `speakers: false`.
- Summary: Workers AI `@cf/meta/llama-3.2-3b-instruct` writes 1-2 plain
  lines (what was seen, what needs doing, names/quantities kept exact).
  A summary failure never loses the transcript.

## Current status: code complete, NOT deployed

Validated only by internal fixtures (`node --test test/` - 29 tests: auth,
bounded-read size enforcement incl. lying/chunked Content-Length attacks,
routing, nova-3 path, whisper fallback, summary isolation, rate limit,
Durable-Object idempotency under concurrency, interrupted result write,
record TTL expiry, stale in-flight recovery, per-token and account-wide
audio-seconds budgets, server-side WAV duration parsing). Nothing here has run on a real Cloudflare account and no real
field recording has been through it. Telugu/Hindi/English quality is
unverified. Fixture serialization mimics the DO runtime; live DO behavior
still needs the post-deploy check in step 5.

## Security model

- Per-user bearer tokens (secret `API_TOKENS`, comma-separated). No token,
  no service; an empty token list refuses everyone. Tokens are issued by the
  family, never embedded in the app; the endpoint URL is not a secret -
  access control, not obscurity.
- 25 MB cap enforced by a bounded stream read: the body is read in chunks
  and the connection is cancelled one byte past the cap, so a missing,
  lying or chunked Content-Length cannot exhaust Worker memory.
- A Durable Object (SQLite backend, available on the Workers Free plan)
  owns per-user job coordination with single-threaded, transactional
  updates: stored results are returned for retries (no re-billing),
  concurrent duplicates get 202, and daily budgets (60 requests AND 900
  audio-seconds per token) are checked and incremented atomically. KV was
  rejected for this because it is eventually consistent with no atomic
  read-modify-write (Cloudflare docs say so explicitly).
  Residual duplicate-bill window: a crash after the AI call but before the
  result write can reprocess once after a 10-minute in-flight timeout -
  bounded by the daily budgets.
- Neuron math (Cloudflare pricing, Oct 2026): nova-3 costs 472.73 neurons
  per audio minute over HTTP; whisper-large-v3-turbo about 47; the free
  allocation is 10,000 neurons/day. 900 s/day/token at nova-3 rates is
  ~7,090 neurons - inside the free allocation with headroom for summaries.
  On the Workers Free plan, exceeding Cloudflare quotas FAILS instead of
  billing (per Cloudflare docs); verify the account plan in step 1 anyway.
- Optional RATE_LIMITER binding: 20 requests per token per minute.
- Audio is processed in memory and never stored.

## Deploy steps (user-approved scope: one private backend, verify free
allowance first, no paid usage, no changes to existing sites)

1. Sign in to the Cloudflare dashboard; check Workers AI usage/limits for
   the account before deploying (free daily allocation; verify no paid
   overage can trigger - if that cannot be verified, stop and report).
2. `npm i -g wrangler && wrangler login` (or API token with Workers edit).
3. `wrangler secret put API_TOKENS` (comma-separated, one per phone).
4. `wrangler deploy` from this directory. The Durable Object migration in
   wrangler.toml applies automatically - no namespace to create. If the
   `[[ratelimits]]` binding shape has changed in current docs, stop and
   report - do not deploy without the limit.
5. `GET /health` check, then one PUBLIC / licensed sample recording (or a
   recording the user explicitly volunteers for this test - no family
   member's data by default): verify nova-3 diarization, the summary, and
   that a duplicate retry returns the stored result without a second
   transcription. Record the results honestly in the app copy.

## Endpoints

- `GET /health` - liveness, no auth.
- `POST /v1/transcribe` - raw audio bytes, `Authorization: Bearer <token>`,
  optional `X-Note-Id` (idempotency key). Duration is derived from the
  audio bytes server-side (exact for WAV, conservative estimate otherwise);
  no client-reported duration is trusted.
  `{status:'done', text, summary, speakers, engine}`, `202 {status:
  'pending'}` when the same note is already in flight (the app polls again
  after ~45 s and gets the stored result - no re-upload wait), or JSON
  error with 400/401/413/422/429/500.
