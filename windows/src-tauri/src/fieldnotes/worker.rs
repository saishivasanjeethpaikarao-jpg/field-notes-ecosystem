//! Production WorkerApi impl over reqwest (blocking) against the verified
//! Worker contract (worker.js @ f5c3ab7). Compiler-checked only; no live
//! call has ever been made from this crate.

use fn_client::{TranscriptPayload, WorkerApi};

/// Deployed Worker origin (same constant the Android app uses,
/// field_notes/lib/main.dart).
pub const WORKER_BASE: &str = "https://field-notes-transcribe.saishivasanjeethpaikarao.workers.dev";

pub struct FnWorkerApi {
    client: reqwest::blocking::Client,
    /// Device bearer token from the device-link flow. Absent while the
    /// Desktop OAuth client decision is pending: every call then returns
    /// the Worker's own 401 shape and the UI shows "not linked".
    bearer: Option<String>,
    base: String,
}

impl FnWorkerApi {
    pub fn new(bearer: Option<String>) -> Self {
        FnWorkerApi {
            client: reqwest::blocking::Client::new(),
            bearer,
            base: WORKER_BASE.to_string(),
        }
    }

    /// Diagnostic-only construction against an explicit base URL, used by
    /// `--fn-smoke-net` to run this real request/parsing code against a
    /// local mock. The production path above has no override: no env var
    /// or flag retargets the app, so no caller-supplied base or token can
    /// leak through normal operation.
    #[allow(dead_code)] // exercised by the CI smoke-net gate
    pub(crate) fn with_base(bearer: Option<String>, base: &str) -> Self {
        FnWorkerApi {
            client: reqwest::blocking::Client::new(),
            bearer,
            base: base.trim_end_matches('/').to_string(),
        }
    }

    pub fn set_bearer(&mut self, token: String) {
        self.bearer = Some(token);
    }

    pub fn is_linked(&self) -> bool {
        self.bearer.is_some()
    }
}

impl WorkerApi for FnWorkerApi {
    fn transcribe(
        &self,
        wav: &[u8],
        note_id: &str,
        language: &str,
    ) -> Result<(u16, Option<TranscriptPayload>), String> {
        let Some(token) = &self.bearer else {
            // Mirror the Worker's 401 so fn-client treats it as the
            // permanent "not linked" failure it is, not a retryable error.
            return Ok((401, None));
        };
        let resp = self
            .client
            .post(format!("{}/v1/transcribe", self.base))
            .bearer_auth(token)
            .header("X-Audio-Language", language)
            .header("X-Note-Id", note_id)
            .body(wav.to_vec())
            .send()
            .map_err(|e| format!("transcribe transport error: {e}"))?;
        let status = resp.status().as_u16();
        if status == 200 {
            let payload = resp
                .json::<TranscriptPayloadWire>()
                .map_err(|e| format!("200 with unparseable payload: {e}"))?;
            Ok((
                200,
                Some(TranscriptPayload {
                    text: payload.text,
                    speakers: payload.speakers,
                    vtt: payload.vtt,
                    engine: payload.engine,
                }),
            ))
        } else {
            Ok((status, None))
        }
    }
}

#[derive(serde::Deserialize)]
struct TranscriptPayloadWire {
    text: String,
    speakers: String,
    vtt: String,
    engine: String,
}
