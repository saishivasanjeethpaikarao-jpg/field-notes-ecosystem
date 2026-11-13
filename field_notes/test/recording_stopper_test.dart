import 'dart:async';

import 'package:fake_async/fake_async.dart';
import 'package:field_notes/recording_stopper.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('RecordingStopper', () {
    test('immediate success finishes once and never reports unknown', () {
      fakeAsync((async) {
        var nativeCalls = 0;
        final settled = <String?>[];
        var unknowns = 0;
        final stopper = RecordingStopper(
          stopNative: () {
            nativeCalls++;
            return Future<String?>.value('/tmp/a.wav');
          },
          onSettled: (path) async => settled.add(path),
          onUnknown: () => unknowns++,
        );
        unawaited(stopper.requestStop());
        async.flushMicrotasks();
        expect(nativeCalls, 1);
        expect(settled, ['/tmp/a.wav']);
        expect(unknowns, 0);
        expect(stopper.finished, isTrue);
      });
    });

    test('timed-out stop that settles late still finishes exactly once', () {
      fakeAsync((async) {
        final completer = Completer<String?>();
        var nativeCalls = 0;
        final settled = <String?>[];
        var unknowns = 0;
        final stopper = RecordingStopper(
          stopNative: () {
            nativeCalls++;
            return completer.future;
          },
          onSettled: (path) async => settled.add(path),
          onUnknown: () => unknowns++,
        );
        unawaited(stopper.requestStop());
        async.flushMicrotasks();
        expect(settled, isEmpty);
        async.elapse(const Duration(seconds: 11));
        async.flushMicrotasks();
        // Bounded wait gave up: capture state unknown, honestly reported.
        expect(unknowns, 1);
        expect(settled, isEmpty);
        expect(stopper.hasPendingNativeStop, isTrue);
        // The native call completes after the UI timed out: the stop is
        // still finished for real (service off, note saved) via the late
        // handler, not dropped.
        completer.complete('/tmp/late.wav');
        async.flushMicrotasks();
        expect(settled, ['/tmp/late.wav']);
        expect(nativeCalls, 1);
      });
    });

    test('retry after timeout awaits the SAME native call, finishes once',
        () {
      fakeAsync((async) {
        final completer = Completer<String?>();
        var nativeCalls = 0;
        final settled = <String?>[];
        var unknowns = 0;
        final stopper = RecordingStopper(
          stopNative: () {
            nativeCalls++;
            return completer.future;
          },
          onSettled: (path) async => settled.add(path),
          onUnknown: () => unknowns++,
        );
        unawaited(stopper.requestStop());
        async.flushMicrotasks();
        async.elapse(const Duration(seconds: 11));
        async.flushMicrotasks();
        unawaited(stopper.requestStop()); // he taps Stop again
        async.flushMicrotasks();
        // Never two overlapping native stop() calls.
        expect(nativeCalls, 1);
        completer.complete('/tmp/late.wav');
        async.flushMicrotasks();
        // Awaited path and late handler both see the completion; exactly
        // one finish runs (one note, one service settle).
        expect(settled, ['/tmp/late.wav']);
        expect(unknowns, 1);
      });
    });

    test('timed-out stop that ERRORS late never finishes as success', () {
      fakeAsync((async) {
        final completer = Completer<String?>();
        final settled = <String?>[];
        var unknowns = 0;
        final stopper = RecordingStopper(
          stopNative: () => completer.future,
          onSettled: (path) async => settled.add(path),
          onUnknown: () => unknowns++,
        );
        unawaited(stopper.requestStop());
        async.flushMicrotasks();
        async.elapse(const Duration(seconds: 11));
        async.flushMicrotasks();
        expect(unknowns, 1);
        // A native error is not proof the mic stopped: no success path.
        completer.completeError(StateError('native stop failed'));
        async.flushMicrotasks();
        expect(settled, isEmpty);
        expect(stopper.finished, isFalse);
        // The errored future is done, so a retry may issue a FRESH call.
        expect(stopper.hasPendingNativeStop, isFalse);
      });
    });

    test('immediate native error reports unknown and allows a fresh retry',
        () {
      fakeAsync((async) {
        var nativeCalls = 0;
        final outcomes = <Future<String?>>[
          Future<String?>.error(StateError('first stop failed')),
          Future<String?>.value('/tmp/retry.wav'),
        ];
        final settled = <String?>[];
        var unknowns = 0;
        final stopper = RecordingStopper(
          stopNative: () => outcomes[nativeCalls++],
          onSettled: (path) async => settled.add(path),
          onUnknown: () => unknowns++,
        );
        unawaited(stopper.requestStop());
        async.flushMicrotasks();
        // Honest unknown state; the failed stop is not treated as done.
        expect(unknowns, 1);
        expect(settled, isEmpty);
        expect(stopper.finished, isFalse);
        unawaited(stopper.requestStop()); // retry
        async.flushMicrotasks();
        expect(nativeCalls, 2); // errored future was done: fresh call
        expect(settled, ['/tmp/retry.wav']);
        expect(unknowns, 1);
      });
    });

    test('a settled session ignores further stop presses', () {
      fakeAsync((async) {
        var nativeCalls = 0;
        final settled = <String?>[];
        final stopper = RecordingStopper(
          stopNative: () {
            nativeCalls++;
            return Future<String?>.value('/tmp/a.wav');
          },
          onSettled: (path) async => settled.add(path),
          onUnknown: () {},
        );
        unawaited(stopper.requestStop());
        async.flushMicrotasks();
        unawaited(stopper.requestStop()); // extra press after completion
        unawaited(stopper.requestStop());
        async.flushMicrotasks();
        expect(nativeCalls, 1);
        expect(settled, ['/tmp/a.wav']);
      });
    });
  });
}
