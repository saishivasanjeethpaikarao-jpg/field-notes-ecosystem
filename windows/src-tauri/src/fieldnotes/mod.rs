//! Field Notes meeting capture: shell-side integration of the fn-client
//! protocol core and the fn-audio-helper sidecar.
//!
//! INTEGRATION PREP STATUS (2026-11-15): compiler-checked only. No runtime
//! capture has ever run; no live Worker call has ever been made from this
//! module. Known gaps before any delivery claim:
//!   - Process picker: consent needs the user to pick WHICH app; audio
//!     session enumeration (which processes are producing sound) is not
//!     built. v1 start takes an explicit pid from the caller.
//!   - Device link: the Desktop OAuth client decision is pending (parent,
//!     16:35 report). Until then no bearer token exists and capture-start
//!     refuses with "not linked".
//!   - Mic (father's own voice) is not mixed in v1; loopback captures only
//!     what the meeting app plays back. Documented, not hidden.
//!   - Whole-device fallback (helper ExcludeSelf) exists in helper.rs but
//!     start_capture refuses it: the consent core has no scope variant for
//!     it yet, and the protocol requires its own explicit wider-scope
//!     consent. Not silently available.
//!   - Slide vision: gate only, can never be granted in this build.

pub mod helper;
pub mod worker;

use fn_client::consent::{CaptureScope, ConsentSet};
use fn_client::{Ledger, MeetingSession, Sleeper, UploadOutcome, CHUNK_SECONDS};
use std::sync::{mpsc, Mutex};
use tauri::{AppHandle, Emitter, Manager, State};

// The helper captures s16 stereo (CAPTURE_CHANNELS=2 in the C source) at the
// rate we request; we ask for 16 kHz and downmix to mono here: 600s mono s16
// = 19.2 MB, under both Worker caps, and Whisper's preferred input. Stereo
// 600s would be 38.4 MB and violate the 25 MB body cap - never chunk stereo.
const SAMPLE_RATE: u32 = 16_000;
const HELPER_CHANNELS: usize = 2;
const SECONDS_PER_READ: usize = 1;
const MONO_CHUNK_BYTES: usize = CHUNK_SECONDS as usize * SAMPLE_RATE as usize * 2;
const STEREO_BLOCK_BYTES: usize =
    SECONDS_PER_READ * SAMPLE_RATE as usize * HELPER_CHANNELS * 2;

struct ThreadSleeper;
impl Sleeper for ThreadSleeper {
    fn sleep(&mut self, d: std::time::Duration) {
        std::thread::sleep(d);
    }
}

#[derive(Default)]
pub struct FnState {
    inner: Mutex<FnInner>,
}

#[derive(Default)]
struct FnInner {
    consent: ConsentSet,
    bearer: Option<String>,
    stop_tx: Option<mpsc::Sender<()>>,
    status: FnStatus,
    last_ledger: Option<LedgerSnapshot>,
}

#[derive(Clone, serde::Serialize, Default)]
pub struct FnStatus {
    pub capturing: bool,
    pub meeting_id: Option<String>,
    pub scope_label: Option<String>,
    pub chunks_acked: u32,
    pub chunks_discarded: u32,
    pub last_event: Option<String>,
}

/// Metadata-only ledger view for the UI and for persistence. NO audio.
#[derive(Clone, serde::Serialize)]
pub struct LedgerSnapshot {
    pub session_id: String,
    pub rows: Vec<LedgerRowView>,
    pub coverage_gap_count: usize,
}

#[derive(Clone, serde::Serialize)]
pub struct LedgerRowView {
    pub start_s: u32,
    pub end_s: u32,
    pub state: String,
}

fn snapshot(ledger: &Ledger) -> LedgerSnapshot {
    let rows: Vec<LedgerRowView> = ledger
        .rows
        .values()
        .map(|r| LedgerRowView {
            start_s: r.start_s,
            end_s: r.end_s,
            state: format!("{:?}", r.state),
        })
        .collect();
    LedgerSnapshot {
        session_id: ledger.session_id.clone(),
        coverage_gap_count: ledger.coverage_gaps().len(),
        rows,
    }
}

/// Downmix s16 stereo to s16 mono (average L/R). dst must be half src len.
fn downmix_stereo_s16(src: &[u8], dst: &mut [u8]) {
    for (frame, out) in src.chunks_exact(4).zip(dst.chunks_exact_mut(2)) {
        let l = i16::from_le_bytes([frame[0], frame[1]]) as i32;
        let r = i16::from_le_bytes([frame[2], frame[3]]) as i32;
        let m = ((l + r) / 2) as i16;
        out.copy_from_slice(&m.to_le_bytes());
    }
}

/// Wrap raw s16 mono PCM in a RIFF/WAV header (Worker prefers WAV).
fn wav_bytes(pcm: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(44 + pcm.len());
    let data_len = pcm.len() as u32;
    out.extend_from_slice(b"RIFF");
    out.extend_from_slice(&(36 + data_len).to_le_bytes());
    out.extend_from_slice(b"WAVEfmt ");
    out.extend_from_slice(&16u32.to_le_bytes()); // fmt chunk size
    out.extend_from_slice(&1u16.to_le_bytes()); // PCM
    out.extend_from_slice(&1u16.to_le_bytes()); // mono
    out.extend_from_slice(&SAMPLE_RATE.to_le_bytes());
    out.extend_from_slice(&(SAMPLE_RATE * 2).to_le_bytes()); // byte rate
    out.extend_from_slice(&2u16.to_le_bytes()); // block align
    out.extend_from_slice(&16u16.to_le_bytes()); // bits
    out.extend_from_slice(b"data");
    out.extend_from_slice(&data_len.to_le_bytes());
    out.extend_from_slice(pcm);
    out
}

#[tauri::command]
pub fn fn_probe() -> Result<helper::ProbeResult, String> {
    helper::probe()
}

/// Apps the user can pick for audio capture (process picker data).
/// The picker UI must pass the chosen pid to BOTH fn_grant_audio_consent
/// and fn_start_capture; consent never covers a different app.
#[tauri::command]
pub fn fn_list_audio_apps() -> Result<Vec<helper::AudioSessionInfo>, String> {
    helper::list_sessions()
}

/// Record the user's explicit per-meeting audio consent. The UI calls this
/// only from the audio toggle turning ON, with the exact app it named.
/// Toggles default OFF; there is no implicit grant.
#[tauri::command]
pub fn fn_grant_audio_consent(
    state: State<'_, FnState>,
    meeting_id: String,
    app_name: String,
    pid: u32,
) -> Result<(), String> {
    let mut inner = state.inner.lock().map_err(|_| "state poisoned")?;
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0);
    inner
        .consent
        .grant(&meeting_id, CaptureScope::ProcessAudio { app_name, pid }, now)
        .map_err(|_| "scope not grantable in this build".to_string())
}

#[tauri::command]
pub fn fn_revoke_audio_consent(
    state: State<'_, FnState>,
    meeting_id: String,
    app_name: String,
    pid: u32,
) -> Result<(), String> {
    let mut inner = state.inner.lock().map_err(|_| "state poisoned")?;
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0);
    inner
        .consent
        .revoke(&meeting_id, &CaptureScope::ProcessAudio { app_name, pid }, now);
    Ok(())
}

/// Slide-vision status for the UI: always unauthorized in this build.
/// Exists so the toggle can render disabled with its honest reason.
#[tauri::command]
pub fn fn_slide_vision_status() -> serde_json::Value {
    serde_json::json!({
        "authorized": false,
        "reason": "Slide upload/vision extraction is not authorized. Changed slides can only timestamp the transcript in this build."
    })
}

#[tauri::command]
pub fn fn_capture_status(state: State<'_, FnState>) -> Result<FnStatus, String> {
    let inner = state.inner.lock().map_err(|_| "state poisoned")?;
    Ok(inner.status.clone())
}

#[tauri::command]
pub fn fn_start_capture(
    state: State<'_, FnState>,
    app: AppHandle,
    meeting_id: String,
    app_name: String,
    pid: u32,
    language: String,
) -> Result<(), String> {
    let mut inner = state.inner.lock().map_err(|_| "state poisoned")?;
    if inner.stop_tx.is_some() {
        return Err("a capture session is already running".into());
    }
    let scope = CaptureScope::ProcessAudio {
        app_name: app_name.clone(),
        pid,
    };
    if !inner.consent.is_granted(&meeting_id, &scope) {
        return Err("no consent grant for this app in this meeting".into());
    }
    let Some(bearer) = inner.bearer.clone() else {
        return Err("device not linked (Desktop sign-in pending decision)".into());
    };

    let (stop_tx, stop_rx) = mpsc::channel::<()>();
    inner.stop_tx = Some(stop_tx);
    inner.status = FnStatus {
        capturing: true,
        meeting_id: Some(meeting_id.clone()),
        scope_label: Some(format!("{app_name} (selected app only)")),
        ..FnStatus::default()
    };

    let session_id = format!("{meeting_id}-{}", std::process::id());
    std::thread::spawn(move || {
        run_capture(app, session_id, pid, language, bearer, stop_rx);
    });
    Ok(())
}

fn run_capture(
    app: AppHandle,
    session_id: String,
    pid: u32,
    language: String,
    bearer: String,
    stop_rx: mpsc::Receiver<()>,
) {
    enum End {
        UserStop,
        HelperEnded,
        Failed(String),
        DailyLimit,
    }

    let api = worker::FnWorkerApi::new(Some(bearer));
    let mut session = MeetingSession::new(&api, ThreadSleeper, &session_id, &language);

    let mut helper = match helper::HelperSession::start(
        &helper::CaptureTarget::IncludeProcess(pid),
        SAMPLE_RATE,
    ) {
        Ok(h) => h,
        Err(e) => {
            finish_state(&app, &e, None);
            return;
        }
    };

    let mut idx: u32 = 0;
    let mut mono = vec![0u8; MONO_CHUNK_BYTES];
    let mut mono_filled = 0usize;
    let mut stereo_block = vec![0u8; STEREO_BLOCK_BYTES];
    let end: End;

    loop {
        if stop_rx.try_recv().is_ok() {
            end = End::UserStop;
            break;
        }
        match helper.read_pcm(&mut stereo_block) {
            Ok(true) => downmix_stereo_s16(&stereo_block, &mut mono[mono_filled..mono_filled + STEREO_BLOCK_BYTES / 2]),
            Ok(false) => {
                end = End::HelperEnded;
                break;
            }
            Err(e) => {
                end = End::Failed(format!("pcm: {e}"));
                break;
            }
        }
        mono_filled += STEREO_BLOCK_BYTES / 2;
        if mono_filled == MONO_CHUNK_BYTES {
            let start_s = idx * CHUNK_SECONDS;
            let end_s = start_s + CHUNK_SECONDS;
            let outcome = session.capture_chunk(idx, wav_bytes(&mono), start_s, end_s);
            report_outcome(&app, idx, &outcome);
            match outcome {
                UploadOutcome::Acked => bump(&app, true),
                UploadOutcome::DailyLimit => {
                    // Free daily allowance spent: the chunk was dropped by
                    // fn-client and the row marked captured-discarded-limit.
                    // Stop capturing rather than discard further audio.
                    bump(&app, false);
                    end = End::DailyLimit;
                    break;
                }
                UploadOutcome::PermanentFailure(_) | UploadOutcome::RetryExhausted => {
                    bump(&app, false);
                }
            }
            idx += 1;
            mono_filled = 0;
        }
    }

    helper.stop();

    match end {
        End::UserStop | End::HelperEnded => {
            // Flush the partial chunk so a clean stop has full coverage.
            if mono_filled > 0 {
                let start_s = idx * CHUNK_SECONDS;
                let end_s = start_s + (mono_filled / 2) as u32 / SAMPLE_RATE;
                let outcome = session.capture_chunk(
                    idx,
                    wav_bytes(&mono[..mono_filled]),
                    start_s,
                    end_s,
                );
                report_outcome(&app, idx, &outcome);
                bump(&app, matches!(outcome, UploadOutcome::Acked));
            }
        }
        End::DailyLimit => {
            // In-memory partial is discarded with the allowance spent; the
            // uncaptured tail is marked capture-stopped-limit, never uploaded.
            if mono_filled > 0 {
                let start_s = idx * CHUNK_SECONDS;
                let end_s = start_s + (mono_filled / 2) as u32 / SAMPLE_RATE;
                session.mark_stopped(start_s, end_s, fn_client::ChunkState::CaptureStoppedLimit);
            }
        }
        End::Failed(ref e) => {
            let _ = app.emit("fn-capture-error", e.clone());
        }
    }

    let ledger = session.finish();
    let snap = snapshot(&ledger);
    if let Err(e) = FnState::persist_ledger(&app, &snap) {
        let _ = app.emit("fn-capture-error", format!("ledger persist: {e}"));
    }
    finish_state(&app, "ended", Some(snap));
}

/// Update shared status after a session ends; stash the ledger snapshot.
fn finish_state(app: &AppHandle, last_event: &str, snap: Option<LedgerSnapshot>) {
    if let Some(state) = app.try_state::<FnState>() {
        if let Ok(mut inner) = state.inner.lock() {
            inner.status.capturing = false;
            inner.status.last_event = Some(last_event.to_string());
            if snap.is_some() {
                inner.last_ledger = snap.clone();
            }
        }
    }
    let _ = app.emit(
        "fn-capture-ended",
        serde_json::json!({
            "last_event": last_event,
            "coverage_gaps": snap.map(|s| s.coverage_gap_count),
        }),
    );
}

fn bump(app: &AppHandle, acked: bool) {
    if let Some(state) = app.try_state::<FnState>() {
        if let Ok(mut inner) = state.inner.lock() {
            if acked {
                inner.status.chunks_acked += 1;
            } else {
                inner.status.chunks_discarded += 1;
            }
        }
    }
}

fn report_outcome(app: &AppHandle, idx: u32, outcome: &UploadOutcome) {
    let _ = app.emit(
        "fn-chunk",
        serde_json::json!({ "idx": idx, "outcome": format!("{outcome:?}") }),
    );
}

#[tauri::command]
pub fn fn_stop_capture(state: State<'_, FnState>) -> Result<Option<LedgerSnapshot>, String> {
    let mut inner = state.inner.lock().map_err(|_| "state poisoned")?;
    if let Some(tx) = inner.stop_tx.take() {
        let _ = tx.send(());
    }
    inner.status.capturing = false;
    Ok(inner.last_ledger.clone())
}

impl FnState {
    /// Persist the metadata-only ledger (never audio) under app_data_dir.
    pub fn persist_ledger(app: &AppHandle, snap: &LedgerSnapshot) -> Result<(), String> {
        let dir = app
            .path()
            .app_data_dir()
            .map_err(|e| format!("app_data_dir: {e}"))?;
        std::fs::create_dir_all(&dir).map_err(|e| format!("mkdir: {e}"))?;
        let path = dir.join(format!("ledger-{}.json", snap.session_id));
        let json = serde_json::to_string_pretty(snap).map_err(|e| e.to_string())?;
        std::fs::write(path, json).map_err(|e| format!("write: {e}"))
    }
}
