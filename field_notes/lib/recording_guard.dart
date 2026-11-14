/// Recording lifecycle guard.
///
/// The recorder button must never race the platform recorder: every tap is
/// funneled through this phase machine so exactly one start or stop
/// operation is in flight at a time. A stop pressed while a start is still
/// settling is remembered and honored the moment native capture is live,
/// instead of launching a second operation.
///
/// Pure Dart on purpose: the transition rules are unit-tested without the
/// platform recorder.
library;

enum RecordPhase { idle, starting, recording, stopping }

class RecordingGuard {
  RecordPhase phase = RecordPhase.idle;

  bool get acceptsNotificationStop =>
      phase == RecordPhase.recording || phase == RecordPhase.starting;
  bool _stopRequestedDuringStart = false;

  /// A press from [RecordPhase.idle]. True only for the caller that owns
  /// the start; every other press during a transition returns false.
  bool beginStart() {
    if (phase != RecordPhase.idle) return false;
    phase = RecordPhase.starting;
    _stopRequestedDuringStart = false;
    return true;
  }

  /// Native capture is live; the operation now owns a real recording.
  void startCompleted() {
    if (phase == RecordPhase.starting) phase = RecordPhase.recording;
  }

  /// Start failed, or the capture that just went live was shut down again.
  /// Returns to idle with nothing in flight.
  void startAborted() {
    if (phase == RecordPhase.starting) {
      phase = RecordPhase.idle;
      _stopRequestedDuringStart = false;
    }
  }

  /// Whether the user pressed stop while the start was still settling.
  bool get stopRequestedDuringStart => _stopRequestedDuringStart;

  /// Consumes the stop-during-start request (one-shot).
  bool consumeStopRequestedDuringStart() {
    final r = _stopRequestedDuringStart;
    _stopRequestedDuringStart = false;
    return r;
  }

  /// A press asking to stop. During [RecordPhase.starting] the press is
  /// remembered (returns false - no second operation is launched). From
  /// [RecordPhase.recording] it takes ownership of the stop (returns true).
  /// Every other phase ignores the press.
  bool requestStop() {
    if (phase == RecordPhase.starting) {
      _stopRequestedDuringStart = true;
      return false;
    }
    if (phase != RecordPhase.recording) return false;
    phase = RecordPhase.stopping;
    return true;
  }

  /// Native capture is settled and the note flow has run; back to idle.
  void stopCompleted() {
    if (phase == RecordPhase.stopping) phase = RecordPhase.idle;
  }

  /// The stop operation could not confirm native capture ended (the plugin
  /// hung or threw). Returns to [RecordPhase.recording] so the press can be
  /// retried - never report idle while the mic state is unknown.
  void stopFailed() {
    if (phase == RecordPhase.stopping) phase = RecordPhase.recording;
  }
}
