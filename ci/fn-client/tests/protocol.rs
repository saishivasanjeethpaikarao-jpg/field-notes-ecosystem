//! Protocol tests for the Field Notes Windows meeting-session client core.
//! The MockWorker is a faithful stand-in for the verified Worker contract
//! (worker.js @ f5c3ab7): 200 done / 202 pending / 429 daily budget /
//! 400|401|413|422 permanent / 5xx or transport = retryable, with stored
//! payloads replayed by X-Note-Id without re-charging the daily budget.

use fn_client::*;
use std::cell::RefCell;
use std::collections::HashMap;
use std::time::Duration;

#[derive(Default)]
struct NoSleep;
impl Sleeper for NoSleep {
    fn sleep(&mut self, _d: Duration) {}
}

#[derive(Default)]
struct RecordSleep {
    delays: Vec<Duration>,
}
impl Sleeper for RecordSleep {
    fn sleep(&mut self, d: Duration) {
        self.delays.push(d);
    }
}

#[derive(Clone, Copy, Debug)]
enum Step {
    Done,
    Pending,
    Status(u16),
    TransportErr,
}

struct MockWorker {
    script: RefCell<Vec<Step>>,
    /// note_id -> stored payload; a replay returns it without re-charge.
    stored: RefCell<HashMap<String, TranscriptPayload>>,
    calls: RefCell<u32>,
    charged: RefCell<u32>,
}

impl MockWorker {
    fn new(script: Vec<Step>) -> Self {
        let mut s = script;
        s.reverse(); // pop() yields the first scripted step
        MockWorker {
            script: RefCell::new(s),
            stored: RefCell::new(HashMap::new()),
            calls: RefCell::new(0),
            charged: RefCell::new(0),
        }
    }
}

fn payload(i: u32) -> TranscriptPayload {
    TranscriptPayload {
        text: format!("hello {i}"),
        speakers: "S1".into(),
        vtt: format!("WEBVTT-cue-{i}"),
        engine: "whisper".into(),
    }
}

impl WorkerApi for MockWorker {
    fn transcribe(
        &self,
        _wav: &[u8],
        note_id: &str,
        _language: &str,
    ) -> Result<(u16, Option<TranscriptPayload>), String> {
        *self.calls.borrow_mut() += 1;
        // Idempotency: the Worker stores the payload under X-Note-Id; a
        // replay returns it without consuming daily budget again.
        if let Some(p) = self.stored.borrow().get(note_id) {
            return Ok((200, Some(p.clone())));
        }
        match self.script.borrow_mut().pop().unwrap_or(Step::TransportErr) {
            Step::Done => {
                *self.charged.borrow_mut() += 1;
                let p = payload(*self.charged.borrow());
                self.stored.borrow_mut().insert(note_id.to_string(), p.clone());
                Ok((200, Some(p)))
            }
            Step::Pending => Ok((202, None)),
            Step::Status(c) => Ok((c, None)),
            Step::TransportErr => Err("connection reset".into()),
        }
    }
}

fn wav() -> Vec<u8> {
    vec![0u8; 4096]
}

fn states(s: &MeetingSession<MockWorker, NoSleep>) -> Vec<ChunkState> {
    let mut rows: Vec<&LedgerRow> = s.ledger.rows.values().collect();
    rows.sort_by_key(|r| r.start_s);
    rows.into_iter().map(|r| r.state.clone()).collect()
}

#[test]
fn happy_path_two_chunks_ack_and_stitch() {
    let api = MockWorker::new(vec![Step::Done, Step::Done]);
    let mut s = MeetingSession::new(&api, NoSleep, "mtg-a", "auto");
    assert_eq!(s.capture_chunk(0, wav(), 0, 600), UploadOutcome::Acked);
    assert_eq!(s.capture_chunk(1, wav(), 600, 1200), UploadOutcome::Acked);
    assert_eq!(
        states(&s),
        vec![ChunkState::CapturedUploaded, ChunkState::CapturedUploaded]
    );
    assert!(s.ledger.coverage_gaps().is_empty());
    assert_eq!(s.ledger.stitched_vtt(), "WEBVTT-cue-1WEBVTT-cue-2");
    assert_eq!(*api.charged.borrow(), 2);
    s.finish(); // debug_assert: nothing left in memory
}

#[test]
fn pending_202_retries_then_acks() {
    let api = MockWorker::new(vec![Step::Pending, Step::Done]);
    let mut s = MeetingSession::new(&api, NoSleep, "mtg-b", "en");
    assert_eq!(s.capture_chunk(0, wav(), 0, 600), UploadOutcome::Acked);
    assert_eq!(*api.calls.borrow(), 2);
    assert_eq!(states(&s), vec![ChunkState::CapturedUploaded]);
    s.finish();
}

#[test]
fn daily_limit_429_drops_audio_and_marks_gap() {
    let api = MockWorker::new(vec![Step::Status(429)]);
    let mut s = MeetingSession::new(&api, NoSleep, "mtg-c", "auto");
    assert_eq!(s.capture_chunk(0, wav(), 0, 600), UploadOutcome::DailyLimit);
    // Audio is dropped from memory (finish asserts empty); the range is an
    // honest discarded-limit gap, and the uncaptured tail stops as limit.
    s.mark_stopped(600, 3600, ChunkState::CaptureStoppedLimit);
    assert_eq!(
        states(&s),
        vec![
            ChunkState::CapturedDiscardedLimit,
            ChunkState::CaptureStoppedLimit
        ]
    );
    let gaps = s.ledger.coverage_gaps();
    assert_eq!(gaps.len(), 2);
    assert_eq!(gaps[0].start_s, 0);
    assert_eq!(gaps[1].start_s, 600);
    assert_eq!(*api.charged.borrow(), 0); // 429 never charges
    s.finish();
}

#[test]
fn permanent_failure_422_drops_audio() {
    let api = MockWorker::new(vec![Step::Status(422)]);
    let mut s = MeetingSession::new(&api, NoSleep, "mtg-d", "te");
    assert_eq!(
        s.capture_chunk(0, wav(), 0, 600),
        UploadOutcome::PermanentFailure(422)
    );
    assert_eq!(states(&s), vec![ChunkState::CapturedDiscardedFailure]);
    assert_eq!(s.ledger.coverage_gaps().len(), 1);
    s.finish();
}

#[test]
fn crash_loses_in_flight_audio_by_design() {
    // Six failures exhaust retries: the range stays Capturing with the audio
    // still in memory, awaiting the user's retry/stop choice...
    let api = MockWorker::new(vec![Step::TransportErr; 6]);
    let mut s = MeetingSession::new(&api, NoSleep, "mtg-e", "auto");
    assert_eq!(
        s.capture_chunk(0, wav(), 0, 600),
        UploadOutcome::RetryExhausted
    );
    assert_eq!(states(&s), vec![ChunkState::Capturing]);
    // ...and a process exit (or crash) destroys it: transient capture has no
    // recovery, so the ledger records the honest capture-stopped-crash gap.
    s.mark_crashed();
    assert_eq!(states(&s), vec![ChunkState::CaptureStoppedCrash]);
    let gaps = s.ledger.coverage_gaps();
    assert_eq!(gaps.len(), 1);
    assert_eq!(gaps[0].state, ChunkState::CaptureStoppedCrash);
    s.finish();
}

#[test]
fn idempotent_replay_does_not_recharge() {
    let api = MockWorker::new(vec![Step::Done]);
    let mut s = MeetingSession::new(&api, NoSleep, "mtg-f", "auto");
    assert_eq!(s.capture_chunk(0, wav(), 0, 600), UploadOutcome::Acked);
    assert_eq!(*api.charged.borrow(), 1);
    // A retried POST with the same X-Note-Id replays the stored payload.
    let (code, p) = api.transcribe(&wav(), "mtg-f-chunk-000", "auto").unwrap();
    assert_eq!(code, 200);
    assert_eq!(p.unwrap().vtt, "WEBVTT-cue-1");
    assert_eq!(*api.charged.borrow(), 1, "replay must not re-charge budget");
    s.finish();
}

#[test]
fn retry_backoff_doubles_and_caps_at_8s() {
    let api = MockWorker::new(vec![
        Step::TransportErr,
        Step::TransportErr,
        Step::TransportErr,
        Step::TransportErr,
        Step::TransportErr,
        Step::Done,
    ]);
    let mut s = MeetingSession::new(&api, RecordSleep::default(), "mtg-g", "auto");
    assert_eq!(s.capture_chunk(0, wav(), 0, 600), UploadOutcome::Acked);
    assert_eq!(
        s.sleeper.delays,
        vec![
            Duration::from_millis(500),
            Duration::from_secs(1),
            Duration::from_secs(2),
            Duration::from_secs(4),
            Duration::from_secs(8),
        ]
    );
}

#[test]
fn chunk_plan_covers_full_meeting_without_gaps() {
    // 5h meeting = 30 chunks of 600s (per-request fit only; the daily
    // account/device guards are enforced by the Worker, not the plan).
    let plan = chunk_plan(5 * 3600);
    assert_eq!(plan.len(), 30);
    assert_eq!(plan[0], (0, 600));
    assert_eq!(plan[29], (29 * 600, 5 * 3600));
    for w in plan.windows(2) {
        assert_eq!(w[0].1, w[1].0, "chunks must be contiguous");
    }
    // Sub-chunk remainder lands exactly on the meeting end.
    assert_eq!(chunk_plan(601), vec![(0, 600), (600, 601)]);
    assert_eq!(chunk_plan(0).len(), 0);
}

#[test]
fn coverage_gaps_exclude_uploaded_and_sort_by_time() {
    let api = MockWorker::new(vec![Step::Done, Step::Status(422)]);
    let mut s = MeetingSession::new(&api, NoSleep, "mtg-h", "hi");
    assert_eq!(s.capture_chunk(0, wav(), 1200, 1800), UploadOutcome::Acked);
    assert_eq!(
        s.capture_chunk(1, wav(), 0, 600),
        UploadOutcome::PermanentFailure(422)
    );
    let gaps = s.ledger.coverage_gaps();
    assert_eq!(gaps.len(), 1);
    assert_eq!(gaps[0].start_s, 0);
    assert_eq!(gaps[0].state, ChunkState::CapturedDiscardedFailure);
    s.finish();
}
