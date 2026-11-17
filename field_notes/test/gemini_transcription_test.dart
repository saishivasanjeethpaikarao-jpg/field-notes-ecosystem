import 'dart:io';
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:field_notes/main.dart';
import 'package:field_notes/note.dart';
import 'package:field_notes/review_screen.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:field_notes/gemini_transcription.dart';
import 'package:field_notes/transcription.dart';

import 'cloud_audio_segments_test.dart' show sparseWav, sparseWavMagic;

void main() {
  late Directory dir;
  setUp(() {
    dir = Directory.systemTemp.createTempSync('fn_gemini');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('flutter.baseflow.com/permissions/methods'),
          (call) async => {17: 1},
        );
  });
  tearDown(() {
    GeminiTranscriptionProvider.debugRequest = null;
    dir.deleteSync(recursive: true);
  });
  GeminiTranscriptionProvider provider({
    String language = 'auto',
    bool fresh = false,
  }) => GeminiTranscriptionProvider(
    endpoint: 'https://test',
    token: 'fake',
    noteId: 'visit',
    directory: dir,
    language: language,
    deliberateNewRun: fresh,
  );
  testWidgets(
    'pause while a section is in flight preserves result and never schedules the tail',
    (t) async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            const MethodChannel('com.llfbandit.record/messages'),
            (call) async => null,
          );
      final f = await t.runAsync(() => sparseWav(dir, 301 * 16000));
      final n = Note(
        id: 'pause',
        createdAt: DateTime(2026),
        type: 'Field Visit',
        audioPath: f!.path,
      );
      await t.pumpWidget(
        MaterialApp(
          home: NotesHomePage(debugNotes: [n], debugDirectory: dir),
        ),
      );
      await t.pumpAndSettle();
      final dynamic st = t.state(find.byType(NotesHomePage));
      st.debugConfigureGemini(endpoint: 'https://test', token: 'fake');
      var sends = 0;
      await t.runAsync(() async {
        final entered = Completer<void>(), release = Completer<void>();
        GeminiTranscriptionProvider.debugRequest = (path, h, b) async {
          sends++;
          entered.complete();
          await release.future;
          return {'status': 'done', 'text': 'saved section'};
        };
        final future = st.debugTranscribe(n) as Future<TranscriptResult>;
        try {
          await Future.any([
            entered.future,
            future.then((r) => throw StateError('early result ${r.error}')),
          ]).timeout(const Duration(seconds: 5));
        } catch (e) {
          // Temporary race diagnostic: what does the fixture file actually
          // contain on disk at the moment the provider rejects it?
          final rf = await File(f.path).open();
          final head = await rf.read(44);
          final flen = await rf.length();
          await rf.close();
          final hex = head
              .take(12)
              .map((b) => b.toRadixString(16).padLeft(2, '0'))
              .join(' ');
          final rf2 = await File(f.path).open();
          await rf2.setPosition(flen - 16);
          final tail = await rf2.read(16);
          await rf2.close();
          final magicOk = tail.length == 16 &&
              String.fromCharCodes(tail) ==
                  String.fromCharCodes(sparseWavMagic);
          throw StateError(
            '$e | at-catch: exists=${File(f.path).existsSync()} len=$flen '
            'head44len=${head.length} first12=[$hex] tailMagicOk=$magicOk',
          );
        }
        final duplicate = await st.debugTranscribe(n) as TranscriptResult;
        expect(duplicate.status, TranscriptionStatus.pending);
        expect(sends, 1);
        await st.debugPauseSpeech(n);
        release.complete();
        await future;
      });
      expect(n.speechPartialTranscript, contains('saved section'));
      expect(st.cloudStatesDebug[n.id], 'paused-by-user');
      await t.pump(const Duration(minutes: 3));
      expect(sends, 1);
      await t.pumpWidget(const SizedBox());
    },
  );
  testWidgets('Gemini cannot upload without this phone consent', (t) async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('com.llfbandit.record/messages'),
          (call) async => null,
        );
    final n = Note(
      id: 'gate',
      createdAt: DateTime(2026),
      type: 'Field Visit',
      audioPath: '/not-needed.wav',
    );
    await t.pumpWidget(
      MaterialApp(
        home: NotesHomePage(debugNotes: [n], debugDirectory: dir),
      ),
    );
    await t.pumpAndSettle();
    final dynamic st = t.state(find.byType(NotesHomePage));
    st.debugConfigureGemini(
      endpoint: 'https://test',
      token: 'fake',
      consent: false,
    );
    GeminiTranscriptionProvider.debugRequest = (path, h, b) async =>
        throw StateError('must not upload');
    final r = await t.runAsync(
      () => st.debugTranscribe(n) as Future<TranscriptResult>,
    );
    expect(r!.status, TranscriptionStatus.failed);
    expect(r.error, contains('agree'));
    expect(n.transcript, isEmpty);
  });
  test(
    'cancel stops unsent tail and preserves completed text and original bytes',
    () async {
      final f = await sparseWav(dir, 301 * 16000);
      final length = await f.length();
      var calls = 0;
      GeminiTranscriptionProvider.debugRequest = (path, h, b) async {
        calls++;
        return {'status': 'done', 'text': 'retained'};
      };
      expect(
        (await provider(fresh: true).transcribe(f.path)).status,
        TranscriptionStatus.pending,
      );
      await GeminiTranscriptionProvider.cancelRemaining(dir, 'visit');
      final result = await provider().transcribe(f.path);
      expect(result.status, TranscriptionStatus.failed);
      expect(result.text, contains('retained'));
      expect(calls, 1);
      expect(await f.length(), length);
    },
  );
  testWidgets(
    'visible review refreshes background progress and completed transcript',
    (t) async {
      final updates = ValueNotifier<int>(0);
      addTearDown(updates.dispose);
      final n = Note(
        id: 'visible',
        createdAt: DateTime(2026),
        type: 'Field Visit',
        audioPath: '/missing.wav',
        speechProgress: '1/13 sections',
      );
      await t.pumpWidget(
        MaterialApp(
          home: ReviewScreen(
            note: n,
            canTranscribe: false,
            onSaved: () async {},
            speechUpdates: updates,
            debugDisablePlayback: true,
          ),
        ),
      );
      await t.pumpAndSettle();
      expect(find.text('1/13 sections'), findsOneWidget);
      n.speechProgress = '2/13 sections';
      n.speechPartialTranscript = 'retained draft';
      updates.value++;
      await t.pumpAndSettle();
      expect(find.text('2/13 sections'), findsOneWidget);
      expect(find.text('1/13 sections'), findsNothing);
      n.speechProgress = '';
      n.transcript = 'finished draft';
      updates.value++;
      await t.pumpAndSettle();
      expect(find.text('2/13 sections'), findsNothing);
      await t.scrollUntilVisible(find.text('Draft transcript'),120, scrollable:find.byWidgetPredicate((w)=>w is Scrollable && w.restorationId!='editable'));
      expect(find.text('finished draft'), findsWidgets);
    },
  );
  test('short note sends once with byte hash and returns no summary', () async {
    final f = await sparseWav(dir, 16000);
    var calls = 0;
    GeminiTranscriptionProvider.debugRequest = (path, h, b) async {
      calls++;
      expect(path, 'transcribe');
      expect(h['X-Audio-Sha256']!.length, 64);
      expect(h['X-Audio-Language'], 'auto');
      return {'status': 'done', 'text': 'మాటలు', 'summary': 'unsafe'};
    };
    final r = await provider(fresh: true).transcribe(f.path);
    expect(r.status, TranscriptionStatus.done);
    expect(r.text, 'మాటలు');
    expect(r.summary, isEmpty);
    expect(calls, 1);
  });
  test('long note sends one section at a time; default change does not change pinned language', () async {
    final f = await sparseWav(dir, 301 * 16000);
    final keys = <String>[];
    GeminiTranscriptionProvider.debugRequest = (path, h, b) async {
      keys.add(h['X-Note-Id']!);
      expect(h['X-Audio-Language'], 'te');
      return {'status': 'done', 'text': 'మాటలు'};
    };
    final a = await provider(language: 'te', fresh: true).transcribe(f.path);
    expect(a.status, TranscriptionStatus.pending);
    expect(a.text, contains('0:00-5:00'));
    expect(a.error, contains('1/2'));
    final b = await provider(language: 'en').transcribe(f.path);
    expect(b.status, TranscriptionStatus.done);
    expect(b.requestedLanguage, 'te');
    expect(keys.length, 2);
    expect(keys.first, isNot(keys.last));
    expect(b.text, contains('4:58-5:01'));
  });
  test('quota pause retains tail, resume sends only unsent segment', () async {
    final f = await sparseWav(dir, 301 * 16000);
    var calls = 0;
    var quota = true;
    GeminiTranscriptionProvider.debugRequest = (path, h, b) async {
      calls++;
      if (calls == 1) return {'status': 'done', 'text': 'first'};
      if (quota) return {'status': 'quota'};
      return {'status': 'done', 'text': 'second'};
    };
    await provider(fresh: true).transcribe(f.path);
    final paused = await provider().transcribe(f.path);
    expect(paused.status, TranscriptionStatus.failed);
    expect(paused.error, contains('1/2'));
    quota = false;
    final resumed = await provider().transcribe(f.path);
    expect(resumed.status, TranscriptionStatus.done);
    expect(resumed.text, contains('first'));
    expect(resumed.text, contains('second'));
    expect(calls, 3);
  });
  test(
    'connection failure queries same sent job instead of reuploading',
    () async {
      final f = await sparseWav(dir, 16000);
      var sends = 0, queries = 0;
      GeminiTranscriptionProvider.debugRequest = (path, h, b) async {
        if (path == 'transcribe') {
          sends++;
          throw const SocketException('test');
        }
        queries++;
        expect(b, isNull);
        return {'status': 'done', 'text': 'stored'};
      };
      final a = await provider(fresh: true).transcribe(f.path);
      expect(a.status, TranscriptionStatus.failed);
      final b = await provider().transcribe(f.path);
      expect(b.text, 'stored');
      expect(sends, 1);
      expect(queries, 1);
    },
  );
  test('unknown or failed-final never automatically re-infers', () async {
    final f = await sparseWav(dir, 16000);
    var sends = 0;
    GeminiTranscriptionProvider.debugRequest = (path, h, b) async {
      if (path == 'transcribe') sends++;
      return {
        'status': path == 'transcribe' ? 'failed-final' : 'unknown',
        'error': 'not confirmed',
      };
    };
    await provider(fresh: true).transcribe(f.path);
    await provider().transcribe(f.path);
    expect(sends, 1);
  });
  test(
    'changed original stops without network and empty success cannot complete',
    () async {
      final f = await sparseWav(dir, 16000);
      var calls = 0;
      GeminiTranscriptionProvider.debugRequest = (path, h, b) async {
        calls++;
        return {'status': 'done', 'text': ''};
      };
      final r = await provider(fresh: true).transcribe(f.path);
      expect(r.status, TranscriptionStatus.failed);
      await f.writeAsBytes([
        1,
      ], mode: FileMode.append); // RIFF content digest differs.
      final changed = await provider().transcribe(f.path);
      expect(changed.status, TranscriptionStatus.failed);
      expect(calls, 1);
    },
  );
}
