//! Per-feature consent records for Field Notes Windows.
//!
//! Every capture scope is an INDEPENDENT consent, recorded with its exact
//! scope and the meeting it applies to. Nothing captures without a Granted
//! record that exactly matches the requested scope. Records are metadata
//! only; they never carry audio or frames.
//!
//! LOCAL SCAFFOLD - unit tests run on the next authorized CI; not yet
//! executed (no Rust toolchain in the local sandbox).

/// What may be captured, at the granularity the user agreed to.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum CaptureScope {
    /// INCLUDE-mode process loopback for one named app only.
    ProcessAudio { app_name: String, pid: u32 },
    /// The laptop owner's own microphone: their voice in the room. Required
    /// for complete meeting notes (the owner's voice never reaches loopback
    /// playback), but an independent consent all the same - default OFF,
    /// granted per meeting, and never bundled with app-audio consent.
    Microphone,
    /// Selected-window frames via the OS picker (title at selection time).
    SelectedWindow { title: String },
    /// Upload of changed slide frames for text extraction.
    /// NOT AUTHORIZED: this build can never grant it (gate only).
    SlideVisionUpload,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ConsentState {
    Granted,
    Revoked,
}

#[derive(Clone, Debug)]
pub struct ConsentRecord {
    pub meeting_id: String,
    pub scope: CaptureScope,
    pub state: ConsentState,
    pub at_epoch_s: u64,
}

#[derive(Default)]
pub struct ConsentSet {
    pub records: Vec<ConsentRecord>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ConsentError {
    /// SlideVisionUpload is a gate: it exists so the UI can show the toggle
    /// disabled with its reason, never so it can be switched on.
    FeatureNotAuthorized,
}

impl ConsentSet {
    /// Grant a scope for one meeting. Both default-OFF toggles call this
    /// only from an explicit user action.
    pub fn grant(
        &mut self,
        meeting_id: &str,
        scope: CaptureScope,
        at_epoch_s: u64,
    ) -> Result<(), ConsentError> {
        if matches!(scope, CaptureScope::SlideVisionUpload) {
            return Err(ConsentError::FeatureNotAuthorized);
        }
        self.records.push(ConsentRecord {
            meeting_id: meeting_id.to_string(),
            scope,
            state: ConsentState::Granted,
            at_epoch_s,
        });
        Ok(())
    }

    /// Revoke every grant for this meeting that matches the scope kind.
    pub fn revoke(&mut self, meeting_id: &str, scope: &CaptureScope, at_epoch_s: u64) {
        self.records.push(ConsentRecord {
            meeting_id: meeting_id.to_string(),
            scope: scope.clone(),
            state: ConsentState::Revoked,
            at_epoch_s,
        });
    }

    /// May this scope be captured in this meeting right now? Exact scope
    /// match only: a grant for app A never covers app B, a grant for audio
    /// never covers the window, and last meeting's grant never covers this
    /// meeting.
    pub fn is_granted(&self, meeting_id: &str, scope: &CaptureScope) -> bool {
        let mut granted = false;
        for r in self
            .records
            .iter()
            .filter(|r| r.meeting_id == meeting_id && &r.scope == scope)
        {
            granted = r.state == ConsentState::Granted;
        }
        granted
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn audio() -> CaptureScope {
        CaptureScope::ProcessAudio { app_name: "Zoom".into(), pid: 4242 }
    }

    #[test]
    fn microphone_is_an_independent_grant() {
        let mut c = ConsentSet::default();
        // Granting app audio never covers the microphone, and vice versa.
        c.grant("m1", audio(), 100).unwrap();
        assert!(!c.is_granted("m1", &CaptureScope::Microphone));
        c.grant("m1", CaptureScope::Microphone, 101).unwrap();
        assert!(c.is_granted("m1", &CaptureScope::Microphone));
        // and last meeting's mic grant never covers this meeting
        assert!(!c.is_granted("m2", &CaptureScope::Microphone));
        // revoke ends it
        c.revoke("m1", &CaptureScope::Microphone, 102);
        assert!(!c.is_granted("m1", &CaptureScope::Microphone));
    }

    #[test]
    fn exact_scope_match_only() {
        let mut c = ConsentSet::default();
        c.grant("m1", audio(), 100).unwrap();
        assert!(c.is_granted("m1", &audio()));
        // another pid = another scope
        assert!(!c.is_granted(
            "m1",
            &CaptureScope::ProcessAudio { app_name: "Zoom".into(), pid: 9999 }
        ));
        // audio grant never covers the window
        assert!(!c.is_granted(
            "m1",
            &CaptureScope::SelectedWindow { title: "Zoom".into() }
        ));
        // last meeting's grant never covers this one
        assert!(!c.is_granted("m2", &audio()));
    }

    #[test]
    fn revoke_wins_and_regrant_restores() {
        let mut c = ConsentSet::default();
        c.grant("m1", audio(), 100).unwrap();
        c.revoke("m1", &audio(), 200);
        assert!(!c.is_granted("m1", &audio()));
        c.grant("m1", audio(), 300).unwrap();
        assert!(c.is_granted("m1", &audio()));
    }

    #[test]
    fn slide_vision_upload_can_never_be_granted() {
        let mut c = ConsentSet::default();
        assert_eq!(
            c.grant("m1", CaptureScope::SlideVisionUpload, 100),
            Err(ConsentError::FeatureNotAuthorized)
        );
        assert!(!c.is_granted("m1", &CaptureScope::SlideVisionUpload));
    }
}
