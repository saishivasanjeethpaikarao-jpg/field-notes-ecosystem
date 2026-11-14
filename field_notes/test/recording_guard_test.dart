import 'package:flutter_test/flutter_test.dart';

import 'package:field_notes/recording_guard.dart';

void main() {
  group('RecordingGuard', () {
    test('stale notification Stop never authorizes a new recording', () {
      final g = RecordingGuard();
      expect(g.acceptsNotificationStop, isFalse);
      g.beginStart();
      expect(g.acceptsNotificationStop, isTrue);
      g.startCompleted();
      expect(g.acceptsNotificationStop, isTrue);
      g.requestStop();
      expect(g.acceptsNotificationStop, isFalse);
      g.stopCompleted();
      expect(g.acceptsNotificationStop, isFalse);
    });
    test('a start owns the operation; further presses are ignored', () {
      final g = RecordingGuard();
      expect(g.beginStart(), isTrue);
      expect(g.phase, RecordPhase.starting);
      // 100 taps during a start must not launch 100 operations.
      for (var i = 0; i < 100; i++) {
        expect(g.beginStart(), isFalse);
      }
      expect(g.phase, RecordPhase.starting);
    });

    test('stop during start is remembered, not launched', () {
      final g = RecordingGuard();
      expect(g.beginStart(), isTrue);
      expect(g.requestStop(), isFalse); // no second operation
      expect(g.stopRequestedDuringStart, isTrue);
      // When native capture goes live, the pending stop is honored once.
      expect(g.consumeStopRequestedDuringStart(), isTrue);
      expect(g.consumeStopRequestedDuringStart(), isFalse);
      g.startAborted(); // capture settled and discarded
      expect(g.phase, RecordPhase.idle);
    });

    test('a start that was not stopped during start records normally', () {
      final g = RecordingGuard();
      g.beginStart();
      expect(g.consumeStopRequestedDuringStart(), isFalse);
      g.startCompleted();
      expect(g.phase, RecordPhase.recording);
    });

    test('full cycle: start -> recording -> stop -> idle', () {
      final g = RecordingGuard();
      expect(g.beginStart(), isTrue);
      g.startCompleted();
      expect(g.requestStop(), isTrue);
      expect(g.phase, RecordPhase.stopping);
      // No new start while stopping.
      expect(g.beginStart(), isFalse);
      // No second stop while stopping.
      expect(g.requestStop(), isFalse);
      g.stopCompleted();
      expect(g.phase, RecordPhase.idle);
      // And a fresh recording can begin immediately after.
      expect(g.beginStart(), isTrue);
    });

    test('stop presses are ignored outside recording', () {
      final g = RecordingGuard();
      expect(g.requestStop(), isFalse); // idle
      g.beginStart();
      g.startCompleted();
      g.requestStop();
      g.stopCompleted();
      expect(g.requestStop(), isFalse); // idle again
    });

    test('a failed start returns to idle and can be retried', () {
      final g = RecordingGuard();
      g.beginStart();
      g.startAborted();
      expect(g.phase, RecordPhase.idle);
      expect(g.beginStart(), isTrue);
    });

    test('a failed stop stays honest: back to recording, retry works', () {
      final g = RecordingGuard();
      g.beginStart();
      g.startCompleted();
      expect(g.requestStop(), isTrue);
      // Native capture state unknown - never report idle here.
      g.stopFailed();
      expect(g.phase, RecordPhase.recording);
      // The retry owns a fresh stop operation.
      expect(g.requestStop(), isTrue);
      g.stopCompleted();
      expect(g.phase, RecordPhase.idle);
    });
  });
}
