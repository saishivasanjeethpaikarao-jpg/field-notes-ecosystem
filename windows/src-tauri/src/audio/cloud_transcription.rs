//! Field Notes cloud transcription seam.
//!
//! Replaces Meetily's local STT pipeline (audio/transcription/* backed by
//! whisper-rs / parakeet / ort, now removed per adapt/EXTRACTION-MAP.md).
//! The fn-client crate (ci/fn-client) wires in here: chunks of PCM are
//! WAV-wrapped and uploaded through MeetingSession with transient in-memory
//! audio only. Until that wiring lands, the task below DRAINS the audio
//! channel so the recording pipeline compiles and runs, and emits an honest
//! "transcription unavailable" state instead of fabricating transcripts.

use super::AudioChunk;
use tauri::{AppHandle, Emitter, Runtime};

/// Frontend-facing transcript segment. Shape kept from Meetily's worker so
/// the UI contract is unchanged.
#[derive(Clone, Debug, serde::Serialize, serde::Deserialize)]
pub struct TranscriptUpdate {
    pub text: String,
    pub timestamp: String,
    pub source: String,
    pub sequence_id: u64,
    pub chunk_start_time: f64,
    pub is_partial: bool,
    pub confidence: f32,
    pub audio_start_time: f64,
    pub audio_end_time: f64,
    pub duration: f64,
}

/// Meetily's VAD latch lived in the transcription worker. Speech gating is a
/// fn-client concern now; this stays as a no-op so session start compiles.
pub fn reset_speech_detected_flag() {}

/// Local-model readiness always passed silently before; the cloud path needs
/// a linked device instead. Device-link checks arrive with the fn-client
/// wiring; until then report ready so recording is not blocked.
pub async fn validate_transcription_ready<R: Runtime>(
    _app: &AppHandle<R>,
) -> Result<(), String> {
    Ok(())
}

/// Drains the audio chunk channel so the pipeline runs end to end.
/// TODO(fn-client): accumulate CHUNK_SECONDS of PCM, WAV-wrap, and upload
/// via MeetingSession::capture_chunk; emit TranscriptUpdate on ack.
pub fn start_transcription_task<R: Runtime>(
    app: AppHandle<R>,
    mut transcription_receiver: tokio::sync::mpsc::UnboundedReceiver<AudioChunk>,
) -> tokio::task::JoinHandle<()> {
    tokio::spawn(async move {
        log::warn!(
            "cloud_transcription: fn-client wiring pending; audio is NOT being transcribed"
        );
        let _ = app.emit(
            "transcription-unavailable",
            serde_json::json!({"reason": "cloud transcription wiring pending"}),
        );
        while transcription_receiver.recv().await.is_some() {}
        log::info!("cloud_transcription: audio channel closed");
    })
}
