# Meetily → Field Notes Windows: extraction map (2026-11-15, scaffold only)

Source: /tmp/meetily-src @ 2166bc6fe3ba585580f3f94b79cda7e7b91deb76 (MIT, Zackriya Solutions — copyright + permission notices must ship in the adapted app's About/licenses).

## KEEP — capture core (auditable source, no prebuilt binaries)

| Module | Lines | Role in Field Notes |
|---|---|---|
| audio/capture/system.rs | ~165 | WASAPI output-loopback stream (whole device scope — see consent note) |
| audio/capture/microphone.rs | — | mic capture stream |
| audio/stream.rs | 1133 | StreamBackend/AudioStream abstraction |
| audio/devices/{configuration,discovery,mod}.rs, devices/platform/windows.rs | ~900 | WASAPI device enumeration/config |
| audio/ffmpeg_mixer.rs | 513 | mic+system mix, RMS ducking, timestamp sync |
| audio/buffer_pool.rs | ~100 | buffer reuse |
| audio/vad.rs | 768 | speech activity (chunk-boundary hints, optional v1) |
| audio/recording_state.rs (parts) | 532 | state machine / error types |
| audio/device_monitor.rs | 472 | mid-meeting device swap handling |

## REPLACE — local STT/summary pipeline becomes Field Notes cloud client

| Meetily module | Replacement |
|---|---|
| audio/stt.rs, pipeline.rs, retranscription.rs, whisper_engine/, parakeet_engine/ | fieldnotes_client.rs (this scaffold): session/chunk/idempotency/retry/spool/ledger per windows-protocol.md v2 |
| audio/recording_saver.rs, incremental_saver.rs, recording_saver_old.rs, core-old.rs | spool.rs + ledger.rs: encrypted temp spool, delete-on-ack, coverage ledger |
| summary/ (anthropic/groq/openai/openrouter/ollama clients) | POST /v1/notes/draft on the existing Worker |
| audio/import.rs, decoder.rs | dropped for v1 (meetings only) |

## STRIP — privacy/branding

- posthog-rs 0.3.7 + src/analytics/ + ncommands::{init_analytics,disable_analytics,track_event,identify_user,track_meeting_started,track_recording_started,track_recording_stopped,track_meeting_deleted,track_settings_changed}
- frontend AnalyticsConsentSwitch (no analytics at all)
- tauri-plugin-updater 2.3.0 endpoints → disable or repoint to our own release channel
- HuggingFace model downloads, whisper-rs/parakeet/ort deps and build features (metal/coreml/cuda/vulkan/openblas)
- feedback page external links (meetily.ai, social); Meetily branding; keep LICENSE attribution

## ADD — new Field Notes modules (none exist upstream)

- fieldnotes_client.rs — Worker protocol client (scaffolded this run)
- spool.rs, ledger.rs — encrypted spool + coverage ledger
- consent.rs — per-feature consent records: (1) cloud audio transcription scope (whole-device vs per-process loopback, named), (2) selected-window screen capture (separate), (3) slide vision extraction (separate, currently NOT authorized — gate only)
- capture_window.rs — Windows.Graphics.Capture selected-window frames + local frame-diff gate (PoC algorithm proven in slide_change_poc.py)
- device_link.rs — Google sign-in → POST /v1/device/request (design path, unproven)
- Branding/UI: Field Notes design language (Apple-inspired, shared with Android)

## Consent/UX flow — slide capture (design, gated)

1. Meeting start: app shows exactly what will be captured, as two independent toggles — "Meeting audio (system sound)" and "Selected window (slides)". Both default OFF until the user chooses per meeting; audio toggle names the loopback scope.
2. Window selection uses the OS picker (Windows.Graphics.Capture); the OS shows its own capture border — no silent capture is possible.
3. While running: persistent indicator of what is being captured; frame-diff runs locally; the counter shows "N slide changes queued".
4. Any upload of slide frames or vision extraction is a THIRD consent ("Send changed slides for text extraction") and stays disabled until that feature is authorized. Without it, slide changes only timestamp the transcript ("slide changed at 10:32").
5. Stop/cancel: everything spooled is flushed or discarded per the ledger policy; the notes show capture coverage and any gaps.
