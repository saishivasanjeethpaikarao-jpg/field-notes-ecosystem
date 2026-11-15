pub mod device_link;
pub mod consent;

//! Field Notes Windows meeting-session protocol client, dependency-free core.
//!
//! Semantics proven by the Python PoC (meeting_session_v3.py):
//! - TRANSIENT in-memory audio only: chunks live in `in_flight` and are
//!   dropped on ack, permanent failure, or daily limit. No audio is ever
//!   written to disk in default mode; a crash loses in-flight audio BY
//!   DESIGN and the ledger marks the gap.
//! - Ledger persists metadata only (time ranges, states, idempotency keys),
//!   so notes can render honest coverage: captured-discarded-* vs
//!   capture-stopped-* are distinct states.
//!
//! Worker contract (verified from worker.js @ f5c3ab7):
//!   POST /v1/transcribe  Authorization: Bearer <device token>
//!                        X-Audio-Language: auto|te|hi|en
//!                        X-Note-Id: [A-Za-z0-9_-]{1,80}   (idempotency;
//!                        stored payload replays without re-charge)
//!   body = WAV bytes, <= MAX_AUDIO_BYTES, <= MAX_RECORDING_SECONDS accounted
//!   200 done | 202 pending | 401 not linked | 400/413/422 permanent
//!   429 device-or-account daily budget | 500 retryable

use std::collections::BTreeMap;
use std::time::Duration;

pub const MAX_AUDIO_BYTES: usize = 25 * 1024 * 1024;
pub const MAX_RECORDING_SECONDS: u32 = 1800;
/// 600s at 16kHz mono s16 = ~19.2 MB: under both Worker caps. A 5h meeting
/// plans to 30 chunks (per-request fit only; daily guards are separate).
pub const CHUNK_SECONDS: u32 = 600;

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum ChunkState {
    Capturing,
    CapturedUploaded,
    /// Audio existed in memory; dropped per policy.
    CapturedDiscardedLimit,
    CapturedDiscardedFailure,
    /// No audio exists for the range at all.
    CaptureStoppedCrash,
    CaptureStoppedLimit,
    CaptureStoppedCancel,
}

#[derive(Clone, Debug)]
pub struct LedgerRow {
    pub start_s: u32,
    pub end_s: u32,
    pub state: ChunkState,
    pub vtt: Option<String>,
}

/// Metadata-only session ledger. Contains NO audio. Serialized as JSON in
/// the real app (serde in the production crate; plain structure here).
#[derive(Default)]
pub struct Ledger {
    pub session_id: String,
    pub rows: BTreeMap<String, LedgerRow>,
}

impl Ledger {
    pub fn chunk_key(session: &str, idx: u32) -> String {
        format!("{session}-chunk-{idx:03}")
    }
    /// Ranges the notes must flag as not transcribed, with the honest reason.
    pub fn coverage_gaps(&self) -> Vec<&LedgerRow> {
        let mut rows: Vec<&LedgerRow> = self
            .rows
            .values()
            .filter(|r| r.state != ChunkState::CapturedUploaded)
            .collect();
        rows.sort_by_key(|r| r.start_s);
        rows
    }
    /// Transcript cues in time order.
    pub fn stitched_vtt(&self) -> String {
        let mut rows: Vec<&LedgerRow> = self.rows.values().collect();
        rows.sort_by_key(|r| r.start_s);
        rows.into_iter().filter_map(|r| r.vtt.as_deref()).collect()
    }
}

#[derive(Clone, Debug)]
pub struct TranscriptPayload {
    pub text: String,
    pub speakers: String,
    pub vtt: String,
    pub engine: String,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum UploadOutcome {
    Acked,
    RetryExhausted,
    /// Account/device daily free budget spent: audio dropped, gap marked,
    /// caller pauses capture and marks the rest CaptureStoppedLimit.
    DailyLimit,
    /// 400/401/413/422: audio dropped, gap marked, surfaced to the user.
    PermanentFailure(u16),
}

/// HTTP surface. The production crate implements this over a real client;
/// tests implement a faithful mock of the verified Worker contract.
pub trait WorkerApi {
    /// Returns the Worker's HTTP status and, on 200 done, the payload.
    fn transcribe(
        &self,
        wav: &[u8],
        note_id: &str,
        language: &str,
    ) -> Result<(u16, Option<TranscriptPayload>), String>;
}

/// Backoff is injectable so tests run without sleeping.
pub trait Sleeper {
    fn sleep(&mut self, d: Duration);
}

pub struct MeetingSession<'a, A: WorkerApi, S: Sleeper> {
    pub api: &'a A,
    pub sleeper: S,
    pub ledger: Ledger,
    /// idx -> WAV bytes. Memory only; never serialized, never on disk.
    in_flight: BTreeMap<u32, Vec<u8>>,
    pub language: String,
    pub max_retries: u32,
}

impl<'a, A: WorkerApi, S: Sleeper> MeetingSession<'a, A, S> {
    pub fn new(api: &'a A, sleeper: S, session_id: &str, language: &str) -> Self {
        MeetingSession {
            api,
            sleeper,
            ledger: Ledger {
                session_id: session_id.to_string(),
                ..Ledger::default()
            },
            in_flight: BTreeMap::new(),
            language: language.to_string(),
            max_retries: 6,
        }
    }

    /// Capture finished for one chunk: buffer in memory, then upload.
    pub fn capture_chunk(
        &mut self,
        idx: u32,
        wav: Vec<u8>,
        start_s: u32,
        end_s: u32,
    ) -> UploadOutcome {
        assert!(wav.len() <= MAX_AUDIO_BYTES, "chunk exceeds Worker byte cap");
        assert!(end_s - start_s <= MAX_RECORDING_SECONDS, "chunk exceeds accounted cap");
        let key = Ledger::chunk_key(&self.ledger.session_id, idx);
        self.in_flight.insert(idx, wav);
        self.ledger.rows.insert(
            key.clone(),
            LedgerRow { start_s, end_s, state: ChunkState::Capturing, vtt: None },
        );
        let outcome = self.upload_with_retry(idx, &key);
        let row = self.ledger.rows.get_mut(&key).unwrap();
        match &outcome {
            UploadOutcome::Acked => row.state = ChunkState::CapturedUploaded,
            UploadOutcome::DailyLimit => row.state = ChunkState::CapturedDiscardedLimit,
            UploadOutcome::PermanentFailure(_) => row.state = ChunkState::CapturedDiscardedFailure,
            UploadOutcome::RetryExhausted => {} // stays Capturing; user chooses retry or stop
        }
        if !matches!(outcome, UploadOutcome::RetryExhausted) {
            self.in_flight.remove(&idx); // audio dropped from memory in every terminal path
        }
        outcome
    }

    fn upload_with_retry(&mut self, idx: u32, key: &str) -> UploadOutcome {
        let mut delay = Duration::from_millis(500);
        for _ in 0..self.max_retries {
            let wav = self.in_flight.get(&idx).expect("chunk buffered before upload");
            match self.api.transcribe(wav, key, &self.language) {
                Ok((200, Some(p))) => {
                    self.ledger.rows.get_mut(key).unwrap().vtt = Some(p.vtt);
                    return UploadOutcome::Acked;
                }
                Ok((code @ (400 | 401 | 413 | 422), _)) => {
                    return UploadOutcome::PermanentFailure(code)
                }
                Ok((429, _)) => return UploadOutcome::DailyLimit,
                _ => {
                    // 202 pending, 5xx, transport error: bounded backoff
                    self.sleeper.sleep(delay);
                    delay = (delay * 2).min(Duration::from_secs(8));
                }
            }
        }
        UploadOutcome::RetryExhausted
    }

    /// Process exit/crash: all in-flight audio ceases to exist. Ranges still
    /// Capturing become CaptureStoppedCrash on next launch - audio is gone
    /// by design, and no cleanup claim is made about disk (nothing was ever
    /// written).
    pub fn mark_crashed(&mut self) {
        for row in self.ledger.rows.values_mut() {
            if row.state == ChunkState::Capturing {
                row.state = ChunkState::CaptureStoppedCrash;
            }
        }
        self.in_flight.clear();
    }

    /// 429 received: caller pauses capture and marks the uncaptured tail.
    pub fn mark_stopped(&mut self, start_s: u32, end_s: u32, state: ChunkState) {
        debug_assert!(matches!(
            state,
            ChunkState::CaptureStoppedLimit | ChunkState::CaptureStoppedCancel
        ));
        let key = format!("{}-gap-{start_s:06}", self.ledger.session_id);
        self.ledger.rows.insert(key, LedgerRow { start_s, end_s, state, vtt: None });
    }

    /// User stops the meeting: caller flushes the partial chunk through
    /// capture_chunk first; afterwards nothing may remain buffered.
    pub fn finish(self) -> Ledger {
        debug_assert!(self.in_flight.is_empty());
        self.ledger
    }
}

/// Chunk boundary plan for a meeting of `total_seconds` (no overlap in v1;
/// overlap-dedup is a documented v2 refinement).
pub fn chunk_plan(total_seconds: u32) -> Vec<(u32, u32)> {
    let n = total_seconds.div_ceil(CHUNK_SECONDS);
    (0..n)
        .map(|i| (i * CHUNK_SECONDS, ((i + 1) * CHUNK_SECONDS).min(total_seconds)))
        .collect()
}
