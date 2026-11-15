// Field Notes Windows shell build script.
// Meetily's original build-time downloads (FFmpeg bundling, ONNX Runtime
// bundling, GPU-detection guidance) were removed: local model inference is
// out of scope for this device (see adapt/EXTRACTION-MAP.md and
// adapt/ATTRIBUTION.md; Meetily MIT license retained in LICENSE-THIRD-PARTY).
fn main() {
    tauri_build::build()
}
