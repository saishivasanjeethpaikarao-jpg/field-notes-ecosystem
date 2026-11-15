//! Selected-window screen capture (Windows.Graphics.Capture) - slide-change
//! timestamps ONLY. No frame ever leaves the device, no full frame is ever
//! kept: each processed frame is reduced to a 48x48 luminance signature in
//! memory, diffed against the previous one, and dropped. On a real change
//! the session records { t_offset_s, thumb_hash } (sha256 of the signature -
//! metadata, not an image). Slide upload / vision extraction is not
//! authorized; fn-client's consent core makes SlideVisionUpload ungrantable,
//! and this module MUST NOT retain upload candidates "just in case"
//! (docs/SCREEN-CAPTURE-DESIGN.md).
//!
//! Selection path: the OS picker (GraphicsCapturePicker) ONLY. The OS shows
//! its own selection UI and its capture border on the chosen window - no
//! silent capture is possible by design, and we rely on that property.
//!
//! Detection: the proven slide_change_poc.py algorithm (3/3 transitions,
//! 0 false positives, 24.7x margin on the synthetic stream; real-meeting
//! validation pending): 48x48 luminance signature, mean-abs-diff threshold
//! 3.0. Added here: settle hysteresis + a 2 s minimum between markers so a
//! long slide-fade animation cannot burst markers.
//!
//! STATUS (2026-11-15): static-reviewed only; never compiled or run. First
//! real check is the authorized compile/test milestone. API shapes follow
//! robmikh/screenshot-rs (Microsoft's WGC sample author) and the wgc crate's
//! picker pump.

#![cfg(target_os = "windows")]

use super::FnState;
use fn_client::consent::CaptureScope;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use tauri::{AppHandle, Emitter, Manager, State};

use windows::core::{IInspectable, Interface};
use windows::Foundation::{AsyncStatus, TypedEventHandler};
use windows::Graphics::Capture::{
    Direct3D11CaptureFramePool, GraphicsCaptureItem, GraphicsCapturePicker,
    GraphicsCaptureSession,
};
use windows::Graphics::DirectX::DirectXPixelFormat;
use windows::Win32::Foundation::{HWND, S_OK};
use windows::Win32::Graphics::Direct3D::{D3D_DRIVER_TYPE_HARDWARE, D3D_DRIVER_TYPE_WARP};
use windows::Win32::Graphics::Direct3D11::{
    D3D11CreateDevice, ID3D11Device, ID3D11Resource, ID3D11Texture2D, D3D11_CPU_ACCESS_READ,
    D3D11_CREATE_DEVICE_BGRA_SUPPORT, D3D11_MAPPED_SUBRESOURCE, D3D11_MAP_READ,
    D3D11_SDK_VERSION, D3D11_TEXTURE2D_DESC, D3D11_USAGE_STAGING,
};
use windows::Win32::Graphics::Dxgi::IDXGIDevice;
use windows::Win32::System::WinRT::Direct3D11::{
    CreateDirect3D11DeviceFromDXGIDevice, IDirect3DDxgiInterfaceAccess,
};
use windows::Win32::System::WinRT::{RoInitialize, RO_INIT_MULTITHREADED};
use windows::Win32::UI::Shell::IInitializeWithWindow;
use windows::Win32::UI::WindowsAndMessaging::{
    DispatchMessageW, GetMessageW, TranslateMessage, MSG,
};

/// Mean-abs-diff threshold on the 48x48 luminance signature. Must clear
/// cursor/noise jitter (measured ~3.8 max on the PoC stream) while a real
/// slide transition reads ~45 - 8.0 keeps a >2x margin over noise and a
/// >5x margin under real transitions.
const DIFF_THRESHOLD: f64 = 8.0;
/// Process at most every Nth arrived frame (slide changes do not need the
/// full frame rate; this bounds CPU and GPU readback cost).
const PROCESS_EVERY_NTH: u32 = 6;
/// Minimum seconds between two markers (fade-animation guard).
const MIN_MARK_GAP_S: f64 = 2.0;
const SIG: usize = 48;

#[derive(Clone, serde::Serialize, serde::Deserialize)]
pub struct SlideMarker {
    pub t_offset_s: f64,
    /// sha256 of the 48x48 luminance signature. Metadata, NOT an image.
    pub thumb_hash: String,
    /// On-device OCR lines read at this slide change, when the owner turned
    /// "Slide text notes" on. Text only; the frame itself is never kept.
    /// None = OCR off or unavailable for this change.
    #[serde(default)]
    pub text: Option<Vec<String>>,
}

struct SharedMarkers {
    list: Mutex<Vec<SlideMarker>>,
    /// Frame counter for PROCESS_EVERY_NTH.
    frames: AtomicU64,
    /// Epoch millis of the last marker (fade guard).
    last_marker_ms: AtomicU64,
    /// Set after a marker until the diff falls back under threshold
    /// (hysteresis: one change = one marker, not a burst).
    armed: AtomicBool,
    prev_sig: Mutex<Option<Vec<u8>>>,
    /// Owner's per-meeting choice: read slide text on-device at each change.
    ocr: bool,
    start: std::time::Instant,
}

fn now_ms() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0)
}

/// 48x48 luminance signature from a mapped BGRA frame (nearest sampling).
fn signature(bgra: &[u8], row_pitch: usize, width: usize, height: usize) -> Vec<u8> {
    let mut sig = vec![0u8; SIG * SIG];
    for y in 0..SIG {
        let sy = (y * height / SIG).min(height.saturating_sub(1));
        for x in 0..SIG {
            let sx = (x * width / SIG).min(width.saturating_sub(1));
            let off = sy * row_pitch + sx * 4;
            if off + 2 < bgra.len() {
                let b = bgra[off] as u32;
                let g = bgra[off + 1] as u32;
                let r = bgra[off + 2] as u32;
                sig[y * SIG + x] = ((r * 77 + g * 150 + b * 29) >> 8) as u8;
            }
        }
    }
    sig
}

fn mean_abs_diff(a: &[u8], b: &[u8]) -> f64 {
    let sum: u64 = a
        .iter()
        .zip(b.iter())
        .map(|(x, y)| (*x as i32 - *y as i32).unsigned_abs() as u64)
        .sum();
    sum as f64 / a.len() as f64
}

fn sha256_hex(bytes: &[u8]) -> String {
    use sha2::{Digest, Sha256};
    let digest = Sha256::digest(bytes);
    digest.iter().map(|b| format!("{b:02x}")).collect()
}

/// OS support check (build 17134+ for the picker; session support is the
/// documented gate). Called before the picker is offered.
pub fn wgc_supported() -> bool {
    GraphicsCaptureSession::IsSupported().unwrap_or(false)
}

/// Pick a window with the OS picker and start slide-change timestamping for
/// this meeting. The picker selection IS the user's explicit grant of the
/// exact window; we record CaptureScope::SelectedWindow { title } for this
/// meeting only. Returns immediately; progress arrives as events:
///   fn-window-picked { title }      - selection made, capture starting
///   fn-slide-change { t_offset_s, thumb_hash }
///   fn-window-capture-ended { markers, reason }
/// Fails cleanly when WGC is unsupported or consent cannot be recorded.
#[tauri::command]
pub fn fn_pick_and_start_window_capture(
    app: AppHandle,
    state: State<'_, FnState>,
    meeting_id: String,
    ocr_enabled: bool,
) -> Result<(), String> {
    if !wgc_supported() {
        return Err(
            "Windows screen capture is not supported on this PC (needs Windows 10 1803 or later)."
                .into(),
        );
    }
    if state.is_window_capture_running() {
        return Err("window capture is already running".into());
    }
    // Owner HWND on the UI thread, before the capture thread spawns.
    // HWND holds a raw pointer and is not Send; carry its bits across the
    // thread boundary and rebuild the handle inside the capture thread.
    let hwnd = main_hwnd(&app)?;
    let hwnd_bits = hwnd.0 as usize;
    let app2 = app.clone();
    std::thread::spawn(move || {
        run_window_capture(app2, HWND(hwnd_bits as *mut std::ffi::c_void), meeting_id, ocr_enabled)
    });
    Ok(())
}

#[tauri::command]
pub fn fn_stop_window_capture(state: State<'_, FnState>) -> Result<(), String> {
    state.request_window_capture_stop();
    Ok(())
}

fn main_hwnd(app: &AppHandle) -> Result<HWND, String> {
    use raw_window_handle::{HasWindowHandle, RawWindowHandle};
    let window = app
        .get_webview_window("main")
        .ok_or("main window not found")?;
    let handle = window
        .window_handle()
        .map_err(|e| format!("window handle: {e}"))?;
    match handle.as_raw() {
        RawWindowHandle::Win32(h) => Ok(HWND(h.hwnd.get() as *mut std::ffi::c_void)),
        _ => Err("not a Win32 window".into()),
    }
}

/// Run the OS picker on the calling thread (it needs this thread's message
/// pump). Cancel returns Ok(None). Proven pattern: wgc crate picker.rs.
fn pick_window(hwnd: HWND) -> Result<Option<GraphicsCaptureItem>, String> {
    let picker = GraphicsCapturePicker::new().map_err(|e| format!("picker: {e}"))?;
    let init: IInitializeWithWindow = picker.cast().map_err(|e| format!("picker init: {e}"))?;
    unsafe { init.Initialize(hwnd) }.map_err(|e| format!("picker init: {e}"))?;
    let op = picker
        .PickSingleItemAsync()
        .map_err(|e| format!("picker: {e}"))?;
    let mut msg = MSG::default();
    unsafe {
        loop {
            let r = GetMessageW(&mut msg, None, 0, 0).0;
            if r == -1 {
                return Err("picker message loop failed".into());
            }
            if r == 0 {
                break; // WM_QUIT
            }
            let _ = TranslateMessage(&msg);
            let _ = DispatchMessageW(&msg);
            if op.Status().map_err(|e| format!("picker status: {e}"))? != AsyncStatus::Started {
                break;
            }
        }
    }
    match op.GetResults() {
        Ok(item) => Ok(Some(item)),
        Err(e) if e.code() == S_OK => Ok(None), // user cancelled the picker
        Err(e) => Err(format!("picker: {e}")),
    }
}

fn run_window_capture(app: AppHandle, hwnd: HWND, meeting_id: String, ocr_enabled: bool) {
    if let Err(e) = run_window_capture_inner(&app, hwnd, &meeting_id, ocr_enabled) {
        let _ = app.emit("fn-capture-error", format!("window capture: {e}"));
        finish_window(&app, &meeting_id, Vec::new(), "error");
    }
}

fn run_window_capture_inner(app: &AppHandle, hwnd: HWND, meeting_id: &str, ocr_enabled: bool) -> Result<(), String> {
    unsafe { RoInitialize(RO_INIT_MULTITHREADED) }.ok();

    let Some(item) = pick_window(hwnd)? else {
        finish_window(app, meeting_id, Vec::new(), "cancelled");
        return Ok(());
    };
    let title = item
        .DisplayName()
        .map(|s| s.to_string())
        .unwrap_or_else(|_| "selected window".to_string());

    // The OS pick is the grant. Record it (this meeting, this window only).
    {
        let state = app.try_state::<FnState>().ok_or("state missing")?;
        let now = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_secs())
            .unwrap_or(0);
        state.grant_window_scope(meeting_id, title.clone(), now)?;
    }
    let _ = app.emit("fn-window-picked", serde_json::json!({ "title": title }));

    // D3D11 device (hardware, WARP fallback - proven pattern from
    // robmikh/screenshot-rs d3d.rs).
    let mut d3d_device: Option<ID3D11Device> = None;
    let mut r = unsafe {
        D3D11CreateDevice(
            None,
            D3D_DRIVER_TYPE_HARDWARE,
            windows::Win32::Foundation::HMODULE(std::ptr::null_mut()),
            D3D11_CREATE_DEVICE_BGRA_SUPPORT,
            None,
            D3D11_SDK_VERSION,
            Some(&mut d3d_device),
            None,
            None,
        )
    };
    if r.is_err() {
        r = unsafe {
            D3D11CreateDevice(
                None,
                D3D_DRIVER_TYPE_WARP,
                windows::Win32::Foundation::HMODULE(std::ptr::null_mut()),
                D3D11_CREATE_DEVICE_BGRA_SUPPORT,
                None,
                D3D11_SDK_VERSION,
                Some(&mut d3d_device),
                None,
                None,
            )
        };
    }
    r.map_err(|e| format!("d3d11 device: {e}"))?;
    let d3d_device = d3d_device.ok_or("d3d11 device missing")?;
    let d3d_context = unsafe { d3d_device.GetImmediateContext() }
        .map_err(|e| format!("d3d11 context: {e}"))?;
    let dxgi: IDXGIDevice = d3d_device.cast().map_err(|e| format!("dxgi: {e}"))?;
    let inspectable: IInspectable = unsafe { CreateDirect3D11DeviceFromDXGIDevice(&dxgi) }
        .map_err(|e| format!("direct3d device: {e}"))?;
    let device: windows::Graphics::DirectX::Direct3D11::IDirect3DDevice =
        inspectable.cast().map_err(|e| format!("direct3d device: {e}"))?;

    let size = item.Size().map_err(|e| format!("item size: {e}"))?;
    let frame_pool = Direct3D11CaptureFramePool::CreateFreeThreaded(
        &device,
        DirectXPixelFormat::B8G8R8A8UIntNormalized,
        2,
        size,
    )
    .map_err(|e| format!("frame pool: {e}"))?;
    let session = frame_pool
        .CreateCaptureSession(&item)
        .map_err(|e| format!("capture session: {e}"))?;

    let shared = Arc::new(SharedMarkers {
        list: Mutex::new(Vec::new()),
        frames: AtomicU64::new(0),
        last_marker_ms: AtomicU64::new(0),
        armed: AtomicBool::new(true),
        prev_sig: Mutex::new(None),
        ocr: ocr_enabled,
        start: std::time::Instant::now(),
    });

    // D3D context access from the free-threaded callback is serialized.
    let ctx_mutex = Arc::new(Mutex::new(()));
    let app_cb = app.clone();
    let shared_cb = shared.clone();
    frame_pool
        .FrameArrived(&TypedEventHandler::<Direct3D11CaptureFramePool, IInspectable>::new(
            move |pool, _| {
                let Some(pool) = pool.as_ref() else { return Ok(()) };
                let frame = pool.TryGetNextFrame()?;
                let s = &shared_cb;
                if s.frames.fetch_add(1, Ordering::Relaxed) % PROCESS_EVERY_NTH as u64 != 0 {
                    return Ok(());
                }
                let _guard = ctx_mutex
                    .lock()
                    .map_err(|_| windows::core::Error::from(windows::Win32::Foundation::E_FAIL))?;
                process_frame(&frame, &d3d_device, &d3d_context, s, &app_cb)
                    .unwrap_or(());
                Ok(())
            },
        ))
        .map_err(|e| format!("frame handler: {e}"))?;
    session.StartCapture().map_err(|e| format!("start: {e}"))?;

    // Wait for stop. Polls the state flag set by fn_stop_window_capture.
    loop {
        std::thread::sleep(std::time::Duration::from_millis(200));
        let stop = app
            .try_state::<FnState>()
            .map(|s| s.take_window_capture_stop())
            .unwrap_or(true);
        if stop {
            break;
        }
    }

    session.Close().map_err(|e| format!("session close: {e}"))?;
    frame_pool.Close().map_err(|e| format!("pool close: {e}"))?;

    let markers = shared.list.lock().map(|l| l.clone()).unwrap_or_default();
    persist_markers(app, meeting_id, &markers);
    finish_window(app, meeting_id, markers, "stopped");
    Ok(())
}

/// Reduce one arrived frame to its signature and maybe record a marker.
/// The frame's pixels never persist: signature in, signature diffed, done.
fn process_frame(
    frame: &windows::Graphics::Capture::Direct3D11CaptureFrame,
    d3d_device: &ID3D11Device,
    d3d_context: &windows::Win32::Graphics::Direct3D11::ID3D11DeviceContext,
    s: &SharedMarkers,
    app: &AppHandle,
) -> windows::core::Result<()> {
    let access: IDirect3DDxgiInterfaceAccess = frame.Surface()?.cast()?;
    let source: ID3D11Texture2D = unsafe { access.GetInterface() }?;

    let mut desc = D3D11_TEXTURE2D_DESC::default();
    unsafe { source.GetDesc(&mut desc) };
    desc.BindFlags = 0;
    desc.MiscFlags = 0;
    desc.Usage = D3D11_USAGE_STAGING;
    desc.CPUAccessFlags = D3D11_CPU_ACCESS_READ.0 as u32;
    let mut staging: Option<ID3D11Texture2D> = None;
    unsafe { d3d_device.CreateTexture2D(&desc, None, Some(&mut staging)) }?;
    let staging = staging
        .ok_or_else(|| windows::core::Error::from(windows::Win32::Foundation::E_FAIL))?;
    let dst: ID3D11Resource = staging.cast()?;
    let src: ID3D11Resource = source.cast()?;
    unsafe { d3d_context.CopyResource(Some(&dst), Some(&src)) };

    let mut mapped = D3D11_MAPPED_SUBRESOURCE::default();
    unsafe { d3d_context.Map(Some(&dst), 0, D3D11_MAP_READ, 0, Some(&mut mapped)) }?;
    let row_pitch = mapped.RowPitch as usize;
    let height = desc.Height as usize;
    let width = desc.Width as usize;
    let len = row_pitch.saturating_mul(height.saturating_sub(1)) + width * 4;
    let pixels =
        unsafe { std::slice::from_raw_parts(mapped.pData as *const u8, len.min(isize::MAX as usize)) };
    let sig = signature(pixels, row_pitch, width, height);

    // Decide on the change while the frame is still mapped, so slide text
    // (when the owner enabled it) can be copied out before the GPU readback
    // is released. The comparison itself only needs the 48x48 signature.
    let mut changed = false;
    let mut ocr_input: Option<(Vec<u8>, usize, usize)> = None;
    {
        let mut prev = s
            .prev_sig
            .lock()
            .map_err(|_| windows::core::Error::from(windows::Win32::Foundation::E_FAIL))?;
        if let Some(p) = prev.as_ref() {
            let d = mean_abs_diff(p, &sig);
            if d < DIFF_THRESHOLD {
                s.armed.store(true, Ordering::Relaxed);
            } else if s.armed.swap(false, Ordering::Relaxed) {
                let last = s.last_marker_ms.load(Ordering::Relaxed);
                if now_ms().saturating_sub(last) as f64 >= MIN_MARK_GAP_S * 1000.0 {
                    changed = true;
                    if s.ocr {
                        let (packed, w, h) =
                            super::ocr::downsample_bgra(pixels, row_pitch, width, height, 1600);
                        if !packed.is_empty() {
                            ocr_input = Some((packed, w, h));
                        }
                    }
                }
            }
        }
        *prev = Some(sig.clone());
    }
    unsafe { d3d_context.Unmap(Some(&dst), 0) };
    drop(staging);

    if changed {
        let t = s.start.elapsed().as_secs_f64();
        s.last_marker_ms.store(now_ms(), Ordering::Relaxed);
        // OCR after Unmap: the packed copy above is plain CPU memory, so the
        // engine never touches GPU resources. Failure keeps the timestamp
        // marker with no text (honest absence, never a fabricated line).
        let text = ocr_input.and_then(|(packed, w, h)| {
            super::ocr::recognize_packed_frame(&packed, w, h).ok()
        });
        let marker = SlideMarker {
            t_offset_s: t,
            thumb_hash: sha256_hex(&sig),
            text,
        };
        let _ = app.emit("fn-slide-change", marker.clone());
        if let Ok(mut list) = s.list.lock() {
            list.push(marker);
        }
    }
    Ok(())
}

fn persist_markers(app: &AppHandle, meeting_id: &str, markers: &[SlideMarker]) {
    let Ok(dir) = app.path().app_data_dir() else { return };
    if std::fs::create_dir_all(&dir).is_err() {
        return;
    }
    let safe: String = meeting_id
        .chars()
        .map(|c| if c.is_alphanumeric() || c == '-' || c == '_' { c } else { '_' })
        .collect();
    let path = dir.join(format!("slide-markers-{safe}.json"));
    if let Ok(json) = serde_json::to_string_pretty(markers) {
        let _ = std::fs::write(path, json);
    }
}

fn finish_window(app: &AppHandle, meeting_id: &str, markers: Vec<SlideMarker>, reason: &str) {
    if let Some(state) = app.try_state::<FnState>() {
        // The per-meeting window grant ends with the session. Revoke BEFORE
        // clearing the title (revoke needs it to name the exact scope).
        let now = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_secs())
            .unwrap_or(0);
        state.revoke_window_scopes(meeting_id, now);
        state.window_capture_finished();
    }
    let _ = app.emit(
        "fn-window-capture-ended",
        serde_json::json!({ "markers": markers, "reason": reason }),
    );
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Synthetic slide frames mirroring slide_change_poc.py: light slide,
    /// dark header bar, bullet rows; B variant differs. Noise speckle and a
    /// moving cursor must NOT fire; a real slide change MUST.
    fn make_frame(w: usize, h: usize, variant: u8, noise_seed: u64, cursor: Option<(usize, usize)>) -> Vec<u8> {
        let mut px = vec![0u8; w * h * 4];
        let set = |px: &mut Vec<u8>, x: usize, y: usize, r: u8, g: u8, b: u8| {
            let o = (y * w + x) * 4;
            px[o] = b; px[o + 1] = g; px[o + 2] = r; px[o + 3] = 255;
        };
        for y in 0..h {
            for x in 0..w {
                set(&mut px, x, y, 250, 250, 248);
            }
        }
        let bar_h = if variant == 0 { h / 6 } else { h / 3 };
        let bar = if variant == 0 { (31u8, 78u8, 121u8) } else { (80u8, 30u8, 30u8) };
        for y in 0..bar_h {
            for x in 0..w {
                set(&mut px, x, y, bar.0, bar.1, bar.2);
            }
        }
        let bullets = if variant == 0 { 3 } else { 5 };
        for i in 0..bullets {
            let y = bar_h + 10 + i * 12;
            for dy in 0..5 {
                for dx in 0..5 {
                    if y + dy < h && 12 + dx < w {
                        set(&mut px, 12 + dx, y + dy, 30, 30, 30);
                    }
                }
            }
        }
        // Noise speckle (deterministic xorshift, amplitude 9 like the PoC).
        let mut s = noise_seed.max(1);
        for _ in 0..300 {
            s ^= s << 13; s ^= s >> 7; s ^= s << 17;
            let x = (s as usize) % w;
            s ^= s << 13; s ^= s >> 7; s ^= s << 17;
            let y = (s as usize) % h;
            let o = (y * w + x) * 4;
            for c in 0..3 {
                let v = px[o + c] as i16 + ((s as i16) % 19 - 9);
                px[o + c] = v.clamp(0, 255) as u8;
            }
        }
        if let Some((cx, cy)) = cursor {
            for dy in 0..9 {
                for dx in 0..6 {
                    if cy + dy < h && cx + dx < w {
                        set(&mut px, cx + dx, cy + dy, 20, 20, 20);
                    }
                }
            }
        }
        px
    }

    #[test]
    fn detects_slide_change_not_noise_or_cursor() {
        let (w, h) = (96usize, 96usize);
        let mut stream: Vec<(u8, Vec<u8>)> = Vec::new();
        // Slide 0 for 15 frames, slide 1 for 15 frames (PoC shape).
        for f in 0..15 {
            stream.push((0, make_frame(w, h, 0, 1000 + f, Some(((f as usize * 5) % 80, 70)))));
        }
        for f in 0..15 {
            stream.push((1, make_frame(w, h, 1, 2000 + f, Some(((f as usize * 7) % 80, 40)))));
        }
        let mut prev: Option<(u8, Vec<u8>)> = None;
        let mut detected = 0;
        let mut same_slide_max = 0.0f64;
        let mut trans_min = f64::MAX;
        for (variant, frame) in &stream {
            let sig = signature(frame, w * 4, w, h);
            if let Some((pv, psig)) = &prev {
                let d = mean_abs_diff(psig, &sig);
                if pv == variant {
                    same_slide_max = same_slide_max.max(d);
                } else {
                    trans_min = trans_min.min(d);
                }
                if d > DIFF_THRESHOLD {
                    detected += 1;
                }
            }
            prev = Some((*variant, sig));
        }
        assert_eq!(detected, 1, "exactly the one real transition must fire");
        assert!(
            trans_min > same_slide_max * 2.0,
            "margin collapsed: transition {trans_min}, noise {same_slide_max}"
        );
    }
}
