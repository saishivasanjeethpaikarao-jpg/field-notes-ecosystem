import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:field_notes/main.dart';
import 'package:field_notes/dragonfly_transcription.dart';
import 'package:field_notes/note.dart';
import 'package:field_notes/transcription.dart';

import 'cloud_audio_segments_test.dart' show sparseWav;

void main() {
  late Directory dir;
  setUp(() {
    dir = Directory.systemTemp.createTempSync('dragonfly_wiring');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('com.llfbandit.record/messages'),
          (_) async => null,
        );
  });
  tearDown(() {
    DragonflyTranscriptionProvider.debugRequest = null;
    dir.deleteSync(recursive: true);
  });
  Future<dynamic> home(WidgetTester t, {List<Note> notes = const []}) async {
    await t.pumpWidget(
      MaterialApp(
        theme: buildFieldNotesTheme(),
        home: NotesHomePage(debugNotes: notes, debugDirectory: dir),
      ),
    );
    await t.pumpAndSettle();
    return t.state(find.byType(NotesHomePage));
  }

  testWidgets(
    'inactive build refuses selection without changing provider or calling service',
    (t) async {
      if (dragonflyUploadsEnabled) return;
      final dynamic s = await home(t);
      s.debugConfigureCloud(endpoint: 'https://test.invalid', token: 'mock');
      var calls = 0;
      DragonflyTranscriptionProvider.debugRequest = (a, b, c) async {
        calls++;
        return {};
      };
      await s.debugSelectProvider('dragonfly');
      await t.pumpAndSettle();
      expect(calls, 0);
      expect(
        find.textContaining('Existing providers are unchanged'),
        findsOneWidget,
      );
    },
  );
  testWidgets('consent cancellation never contacts backend', (t) async {
    if (!dragonflyUploadsEnabled) return;
    final dynamic s = await home(t);
    s.debugConfigureCloud(endpoint: 'https://test.invalid', token: 'mock');
    var calls = 0;
    DragonflyTranscriptionProvider.debugRequest = (a, b, c) async {
      calls++;
      return {};
    };
    final future = s.debugSelectProvider('dragonfly');
    await t.pumpAndSettle();
    expect(find.text('Use Dragonfly?'), findsOneWidget);
    expect(find.textContaining('zero retention'), findsOneWidget);
    await t.tap(find.text('Not now'));
    await t.pumpAndSettle();
    await future;
    expect(calls, 0);
  });
  testWidgets(
    'consent acceptance saves only account-bound notice, never audio',
    (t) async {
      if (!dragonflyUploadsEnabled) return;
      final dynamic state = await home(t);
      state.debugConfigureCloud(
        endpoint: 'https://test.invalid',
        token: 'mock',
      );
      final calls = <String>[];
      bool noAudio = true;
      DragonflyTranscriptionProvider.debugRequest = (path, h, b) async {
        calls.add(path);
        noAudio = noAudio && b == null;
        return {'status': 'accepted'};
      };
      late Future<void> future;
      await t.runAsync(() async {
        future = state.debugSelectProvider('dragonfly');
      });
      await t.pumpAndSettle();
      await t.runAsync(() async {
        await t.tap(find.text('I agree for my recordings'));
        await Future.delayed(const Duration(milliseconds: 100));
      });
      await t.pumpAndSettle();
      await t.runAsync(() async {
        await future;
      });
      expect(calls, ['consent']);
      expect(noAudio, true);
      final settings = await t.runAsync(() => SettingsStore(dir: dir).load());
      expect(settings!['dragonflyConsent'], dragonflyConsentVersion);
      expect(settings['dragonflyAccount'], isNotEmpty);
    },
  );
  testWidgets(
    'activated code wires pending job to status-only and keeps original note',
    (t) async {
      if (!dragonflyUploadsEnabled) return;
      final f = (await t.runAsync(() => sparseWav(dir, 16000)))!;
      final n = Note(
        id: 'dragonfly-note',
        createdAt: DateTime(2026, 11, 14),
        audioPath: f.path,
        durationSec: 1,
        type: 'Observation',
      );
      final dynamic s = await home(t, notes: [n]);
      s.debugConfigureDragonfly(
        endpoint: 'https://test.invalid',
        token: 'mock',
      );
      final calls = <String>[];
      DragonflyTranscriptionProvider.debugRequest = (path, h, b) async {
        calls.add(path);
        return {'status': 'pending'};
      };
      await t.runAsync(() async {
        await s.debugTranscribe(n);
      });
      await t.pump();
      expect(n.speechJobProvider, 'dragonfly');
      expect(calls, ['transcribe']);
      expect(n.speechProgress, isNotEmpty);
      await t.runAsync(() async {
        await s.debugCheckDragonfly(n);
      });
      expect(calls, ['transcribe', 'status']);
      // Revoke while pending: no timer may send another request, persisted consent is cleared.
      DragonflyTranscriptionProvider.debugRequest = (path, h, b) async {
        calls.add(path);
        return {'status': 'revoked'};
      };
      await t.runAsync(() async {
        await s.debugRevokeDragonfly();
      });
      await t.pump();
      expect(calls, ['transcribe', 'status', 'revoke']);
      final r = await t.runAsync<TranscriptResult>(
        () async => await s.debugTranscribe(n) as TranscriptResult,
      );
      expect(r!.status, TranscriptionStatus.failed);
      expect(calls, ['transcribe', 'status', 'revoke']);
      expect(f.existsSync(), true);
      await t.pumpWidget(const SizedBox());
    },
  );
  for (final language in ['auto', 'te', 'hi', 'en']) {
    testWidgets(
      'selected Dragonfly language $language reaches request unchanged',
      (t) async {
        if (!dragonflyUploadsEnabled) return;
        final f = (await t.runAsync(() => sparseWav(dir, 16000)))!;
        final n = Note(
          id: 'language-note',
          createdAt: DateTime(2026, 11, 14),
          audioPath: f.path,
          durationSec: 1,
          type: 'Observation',
        );
        final dynamic state = await home(t, notes: [n]);
        state.debugConfigureDragonfly(
          endpoint: 'https://test.invalid',
          token: 'mock',
          language: language,
        );
        final languages = <String>[];
        DragonflyTranscriptionProvider.debugRequest =
            (path, headers, bytes) async {
              languages.add(headers['X-Audio-Language']!);
              return {'status': 'pending'};
            };
        await t.runAsync(() async {
          await state.debugTranscribe(n);
        });
        await t.pump();
        expect(languages, [language]);
        await t.pumpWidget(const SizedBox());
      },
    );
  }
}
