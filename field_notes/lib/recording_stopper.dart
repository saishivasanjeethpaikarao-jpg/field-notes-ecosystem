import 'dart:async';

/// Settles a native recorder stop exactly once, however it completes.
///
/// A native stop() future can hang past the UI's patience. This class owns
/// the awkward part:
///
/// * While one native stop call is in flight, a retried stop awaits the
///   SAME future - it never issues an overlapping second platform call.
/// * If the UI's bounded wait times out, the pending native call is kept;
///   when it eventually settles, that late completion is routed into the
///   same single finish (service off, note saved, UI settled).
/// * A native stop that THROWS is not proof the microphone stopped: the
///   error path reports capture state as unknown via [onUnknown] and never
///   runs the successful finish for that attempt. Because an errored
///   future has already completed, a later retry may issue a fresh native
///   call.
///
/// One instance per recording session; create a new one for each start.
class RecordingStopper {
  RecordingStopper({
    required Future<String?> Function() stopNative,
    required Future<void> Function(String? path) onSettled,
    required void Function() onUnknown,
    Duration timeout = const Duration(seconds: 10),
  })  : _stopNative = stopNative,
        _onSettled = onSettled,
        _onUnknown = onUnknown,
        _timeout = timeout;

  /// Issues the platform stop; returns the audio path (or null).
  final Future<String?> Function() _stopNative;

  /// Called at most once, with the path from the settled native stop.
  final Future<void> Function(String? path) _onSettled;

  /// Called when capture state becomes unknown (timeout or native error).
  final void Function() _onUnknown;

  final Duration _timeout;

  Future<String?>? _pending;
  bool _settled = false;

  /// Whether the finish (service off, note saved) has run.
  bool get finished => _settled;

  /// Whether a native stop call is still in flight.
  bool get hasPendingNativeStop => _pending != null;

  /// Runs - or re-awaits - the native stop. Safe to call repeatedly: while
  /// a native stop is in flight this never issues a second one.
  Future<void> requestStop() async {
    if (_settled) return;
    final native = _pending ?? _stopNative();
    _pending = native;
    try {
      final path = await native.timeout(_timeout);
      await _finish(path);
    } on TimeoutException {
      // Still pending natively. Route its eventual completion into the
      // same single finish; a late error keeps capture state unknown and
      // frees the retry path (that future is already done).
      native.then(_lateSettled, onError: _lateErrored);
      _onUnknown();
    } catch (_) {
      // The native stop itself failed. This is NOT proof the mic stopped.
      _pending = null; // settled-with-error: a retry may issue a fresh call
      _onUnknown();
    }
  }

  void _lateSettled(String? path) {
    _pending = null;
    unawaited(_finish(path));
  }

  void _lateErrored(Object _) {
    // Mic state unknown; onUnknown was already reported for this attempt.
    // The future is done, so a retry may issue a fresh native call.
    _pending = null;
  }

  Future<void> _finish(String? path) async {
    if (_settled) return; // awaited path vs late handler: first wins
    _settled = true;
    _pending = null;
    await _onSettled(path);
  }
}
