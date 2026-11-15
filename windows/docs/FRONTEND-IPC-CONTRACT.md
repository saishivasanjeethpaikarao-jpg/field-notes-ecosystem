# Field Notes Windows - frontend <-> shell IPC contract (v1, 2026-11-15)

Status: integration prep. The Rust side (src/fieldnotes/) is compiler-checked
only; nothing here has run at runtime. The Next.js frontend replaces
out/index.html; this contract is what it builds against.

## Commands (invoke)

| Command | Args | Returns | Notes |
|---|---|---|---|
| fn_probe | - | ProbeResult { ok, supportsSystemAudio, supportsNativeCapture, error? } | Run at meeting-start screen entry; gates the audio toggle. OS floor: documented build 20348, empirical Win10 2004+; the helper probe is the truth. |
| fn_list_audio_apps | - | AudioSessionInfo[] { pid, name, state } | Process picker data: processes holding sessions on the default render endpoint. Show "active" first; the chosen pid feeds fn_grant_audio_consent AND fn_start_capture - consent never covers a different app. |
| fn_grant_audio_consent | meetingId, appName, pid | () | Only from the audio toggle turning ON. Records the exact scope (this app, this meeting). |
| fn_revoke_audio_consent | meetingId, appName, pid | () | Toggle OFF. |
| fn_start_capture | meetingId, appName, pid, language, micEnabled | () | Refuses: no matching consent grant, no linked device, or session already running. |
| fn_stop_capture | - | LedgerSnapshot \| null | Flushes the partial chunk; returns the metadata-only ledger. |
| fn_capture_status | - | FnStatus { capturing, meetingId?, scopeLabel?, chunksAcked, chunksDiscarded, lastEvent? } | Poll fallback; prefer events. |
| fn_slide_vision_status | - | { authorized: false, reason } | Always unauthorized in this build; the toggle renders disabled with this reason. |
| fn_link_status | - | LinkStatus { linked, state, reason? } | state: approved/pending/revoked/rejected/not-requested/not-linked/error. On approved the bearer is armed. Poll after link begins and on app start. |
| fn_begin_google_link | - | () | Opens the system browser for Google sign-in (identity only, scope `openid email`, Desktop OAuth client, loopback + PKCE, nonce = this install's proof hash). Progress via fn-link events. |
| fn_unlink_device | - | () | Revokes this install on the service, deletes the local secret, clears the bearer. |
| fn_pick_and_start_window_capture | meetingId | () | Windows only. Runs the OS window picker (the pick IS the window consent) and starts slide-change timestamping. Errors when WGC unsupported. |
| fn_stop_window_capture | - | () | Stops window capture; markers persist to app_data_dir/slide-markers-<meeting>.json. |
| fn_grant_mic_consent / fn_revoke_mic_consent | meetingId | () | The owner's own microphone: independent toggle, default OFF, per meeting. Required for complete notes (the owner's voice never reaches loopback playback). Mic-enabled start REFUSES without this grant - never silently proceeds without the owner's voice. |

## Events (listen)

- fn-chunk { idx, outcome } - per 10-minute chunk result (Acked / DailyLimit / PermanentFailure / RetryExhausted).
- fn-capture-error string - helper or transport failure.
- fn-capture-ended { last_event, coverage_gaps } - session finished; render coverage from the ledger.
- fn-link { stage, status?, reason? } - stage: browser-opened / signed-in / done / error. status on done: approved / pending (+reason not-on-family-list). Pending means the owner adds this Google email in the service manage page; the UI says that, never implies a fault.
- fn-window-picked { title } - OS picker selection made; the persistent indicator must list this exact window while live (FnStatus.windowLabel mirrors it).
- fn-slide-change { t_offset_s, thumb_hash } - slide-change timestamp marker (metadata only; no image exists).
- fn-window-capture-ended { markers, reason } - reason: stopped / cancelled / error.

## UI wording rules (binding, from parent review 13:11)

1. Audio toggle names the real scope: "Capture audio from <app> (selected app only)". Never "meeting-only" without naming the app; name the shared-browser risk (a browser playing non-meeting audio in the same process tree is captured).
2. Local transient erasure wording: "No recording is saved on this laptop" - never imply anything about provider-side retention; Settings states the verified Worker behavior only.
3. Both toggles (audio, selected-window) render OFF by default, every meeting. No implicit grants, no remembered consent across meetings.
4. Slide vision toggle renders disabled with fn_slide_vision_status().reason.
5. On 429/DailyLimit: say the free daily allowance is spent and capture has paused; do not suggest upgrades.

## Not in this contract yet (visible gaps, do not fake)

- Process picker backend exists (helper list-sessions + fn_list_audio_apps, compiler-checked only, never run); the picker UI itself is frontend work. Audio format note: the helper emits s16 stereo at the requested rate; the shell requests 16 kHz and downmixes to mono before chunking (600s mono s16 = 19.2 MB, under the Worker caps; stereo 600s would violate the 25 MB body cap).
- Device link / Google sign-in: IMPLEMENTED in fieldnotes/link.rs (Desktop OAuth client created 2026-11-15; Worker accepts it). Static-reviewed only; never run end-to-end.
- Selected-window screen capture (Windows.Graphics.Capture): IMPLEMENTED in fieldnotes/capture.rs (OS picker, frame-diff slide timestamps, markers only). Static-reviewed only; never compiled or run.
- Whole-device audio fallback: intentionally unavailable (no consent scope variant exists for it).
- Mic: consent/capture/mixing implemented (mic.rs: cpal default input, created ONLY inside a consented started session so the OS prompt never appears uninvited; ducking mix into the mono chunk). Speaker-source honesty: after mixing, no attribution claim beyond the Worker's own diarization; FnStatus.mic_live is a scope fact only. Static-reviewed; runtime check uses NON-private test audio only.
