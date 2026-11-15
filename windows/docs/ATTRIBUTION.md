# Field Notes Windows — third-party attribution (draft, ships in-app under About > Licenses)

Field Notes Windows is built from these open-source projects. Both are MIT
licensed; their copyright and permission notices ship with the app.

## Meetily (application shell and audio capture core)
- Copyright (c) 2024 Zackriya Solutions
- Source: https://github.com/Zackriya-Solutions/meetily
- License: MIT (full text in LICENSE-meetily.md / upstream LICENSE.md)
- Adapted commit: 2166bc6fe3ba585580f3f94b79cda7e7b91deb76
- What Field Notes keeps: WASAPI capture core, audio stream/device modules,
  buffer pool, VAD (optional), recording state machine, device monitor,
  Tauri shell. Removed per adapt/EXTRACTION-MAP.md: analytics/telemetry,
  updater, local STT engines (whisper/parakeet/ort), summary providers,
  Python server, llama-helper, Meetily branding and external links.

## OpenWhispr (process-loopback capture helper)
- Copyright (c) 2024 OpenWhispr Team
- Source: https://github.com/GoTo-AI/OpenWhispr
  (resources/windows-system-audio-helper.c)
- License: MIT (full text in ci/helper/LICENSE-openwhispr)
- Upstream file commit: f178fa9fc359a44f43d3e2929dc560198e8addb9
- Field Notes change: INCLUDE-mode patch (ci/helper/include-mode.patch) so
  capture is scoped to the selected meeting process tree; default EXCLUDE
  behavior unchanged.
