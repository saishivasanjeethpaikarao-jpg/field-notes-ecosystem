# Selected-window screen capture - design notes (2026-11-15, prep only)

Scope: timestamp slide changes during a meeting, and NOTHING else in this
build. Frame upload / vision extraction is not authorized; the consent core
makes SlideVisionUpload ungrantable. These notes cover the capture and
local frame-diff only.

## API: Windows.Graphics.Capture (WGC)

- The OS window picker (GraphicsCapturePicker) is the ONLY selection path:
  the OS shows its own UI and its capture border on the selected window.
  No silent capture is possible by design; that is a property we rely on,
  not a limitation.
- OS floor: WGC picker needs Windows 10 1803+ (build 17134); border/freeform
  APIs vary. The helper probe does not cover this - a separate probe is
  needed (GraphicsCaptureSession.IsSupported()).
- Interop from Rust: windows-rs (windows crate) has WGC bindings. Meetily
  does not ship this; OpenWhispr is MIT and its capture approach is a
  reference, but WGC is the documented Microsoft path and needs no
  third-party code beyond windows-rs bindings.

## Frame pipeline (local only)

1. Picker returns the window item -> Direct3D11CaptureFramePool (2 buffers,
   B8G8R8A8) on a dedicated thread.
2. On frame: downscale to a small thumb (e.g. 320 wide) and run the proven
   frame-diff (slide_change_poc.py: 3/3 transitions, 0 false positives,
   24.7x margin on synthetic stream - real-meeting validation pending).
3. On change above threshold: append {t_offset_s, thumb_hash} to the
   session's slide-change list (in memory). No full frame is kept; the
   thumb hash is metadata, not an image.
4. Transcript stitching: "slide changed at 10:32" markers join the VTT in
   time order. That is the entire v1 feature.
5. If SlideVisionUpload is ever authorized later, changed frames would be
   the upload candidates - but that requires its own consent and a parent
   scope decision first. The pipeline MUST NOT retain full frames "just in
   case": retaining upload candidates without authorization is the thing
   the gate exists to prevent.

## Consent + UI

- Separate toggle from audio, default OFF, per meeting (CaptureScope::
  SelectedWindow { title } - exact-window grant, this meeting only).
- Toggle label names the selected window title and notes the OS capture
  border is shown by Windows itself.
- While running: persistent indicator lists what is being captured (app
  audio, window), matching the scope labels in FnStatus.

## Open items

- windows-rs version + feature flags for WGC (Graphics_Capture,
  Win32_Graphics_Direct3D11); not yet in Cargo.toml - adding it is part of
  the next milestone, not done now.
- Minimized-window behavior: WGC keeps capturing minimized windows on most
  builds; the diff naturally goes quiet. Document, do not promise.
- Multi-monitor/DPI: frame pool sizes come from the captured item; no
  assumptions.
