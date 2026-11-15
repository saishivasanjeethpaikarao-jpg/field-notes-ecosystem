# fn-audio-helper provenance

windows-system-audio-helper.c is vendored from OpenWhispr (MIT, copyright
2024 OpenWhispr Team, license text in LICENSE-openwhispr):
- Upstream: https://github.com/GoTo-AI/OpenWhispr (resources/windows-system-audio-helper.c)
- Upstream file commit: f178fa9fc359a44f43d3e2929dc560198e8addb9
- Our changes: include-mode.patch in this directory, applied at vendor time.
  Adds --include-pid N selecting PROCESS_LOOPBACK_MODE_INCLUDE_TARGET_PROCESS_TREE
  so Field Notes captures ONLY the selected meeting process tree instead of
  the whole device mix (user's narrow-capture intent). Default behavior is
  unchanged (EXCLUDE self).
- Platform requirement for process loopback activation params: Windows 11
  22H2+ on desktop (Windows 10 Build 20348 = Server 2022 per MS docs
  https://learn.microsoft.com/en-us/windows/win32/api/audioclientactivationparams/ns-audioclientactivationparams-audioclient_process_loopback_params).
  Older systems must not use this helper; the app's OS check gates it.
- Security review: WASAPI capture only; no network, no disk writes of audio
  (streams PCM to stdout), no persistence. MIT license permits modification
  and redistribution with the copyright notice retained (kept in-file and in
  LICENSE-openwhispr).
