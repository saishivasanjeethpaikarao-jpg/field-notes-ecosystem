# Live verification evidence (2026-11-12, Workers Free plan)

- livetest-flite-input.wav: 9.72s 16kHz mono WAV, speech synthesized locally
  with ffmpeg flite (voice=slt). Fully synthetic, no real person, no private
  content. Text spoken: "This is a field notes test recording. The cotton
  trial in block seven shows good germination after Monday irrigation.
  Follow up on the new seed variety next week."
- livetest-007-response.txt: first live POST /v1/transcribe response
  (X-Note-Id livetest-flite-007). engine=whisper-large-v3-turbo (nova-3
  rejected the input, fallback ran). Transcript + summary accurate.
- livetest-008-response.txt: fresh note id livetest-flite-008, same result.
- Duplicate retry with note id livetest-flite-007 returned the stored
  payload in 0.23s (idempotency verified; not saved as a file).
- nova-3 failure evidence: wrangler tail showed
  "5006: Error: required properties at '/audio' are 'body,contentType'"
  for every input encoding tried (byte array, Uint8Array, ArrayBuffer,
  base64 string, nested {body,contentType}, top-level body/contentType).
- livetest-011-nova3-response.txt: nova-3 SUCCESS (X-Note-Id
  livetest-flite-011) after switching to the official binding shape
  (audio.body as ReadableStream + returnRawResponse:true, per the
  cloudflare-docs DeepgramNova code component). engine=nova-3. Single
  narrator, so speakers:false is expected - Person 1/2 diarization quality
  is NOT validated by this sample and needs a two-speaker recording.
- livetest-012-nova3-smartformat-response.txt: nova-3 with smart_format:true
  - punctuated/capitalized transcript, speakers:true, "Person 1:" label
  formatting exercised end-to-end (single narrator = one Person).
