import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'package:field_notes/cloud_transcription.dart';
import 'package:field_notes/main.dart';
import 'package:field_notes/note.dart';
import 'package:field_notes/notifications.dart';
import 'package:field_notes/transcription.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Directory dir;
  late String audioPath;

  setUp(() {
    TestWidgetsFlutterBinding.ensureInitialized();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('com.llfbandit.record/messages'),
          (call) async => null,
        );
    dir = Directory.systemTemp.createTempSync('fn_cloud');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (call) async => dir.path,
        );
    audioPath = '${dir.path}/rec.wav';
    File(audioPath).writeAsBytesSync(List.filled(2048, 3));
    CloudTranscriptionProvider.debugPostOverride = null;
  });
  tearDown(() {
    CloudTranscriptionProvider.debugPostOverride = null;
    dir.deleteSync(recursive: true);
  });

  CloudTranscriptionProvider make() => CloudTranscriptionProvider(
    endpoint: 'https://example.workers.dev',
    token: 'tok-123',
  );

  test('manual fallback language reaches the real request header', () async {
    final captured = <String, String>{};
    final p = CloudTranscriptionProvider(
      endpoint: 'https://example.workers.dev',
      token: 'test',
      language: 'te',
      clientFactory: () => _FakeHttpClient(captured),
    );
    await p.transcribe(audioPath);
    expect(captured['x-audio-language'], 'te');
  });

  test('empty success is a failure, not permission to erase earlier text', () {
    expect(
      make().testParse(200, '{"status":"done","text":" "}').status,
      TranscriptionStatus.failed,
    );
  });

  testWidgets(
    'new manual run avoids cached results; failed retry reuses its job',
    (tester) async {
      final note = Note(
        id: 'runs',
        createdAt: DateTime(2026),
        type: 'Field Visit',
        audioPath: audioPath,
        transcript: 'old words',
      );
      await tester.pumpWidget(
        MaterialApp(home: NotesHomePage(debugNotes: [note])),
      );
      await tester.pumpAndSettle();
      final st = tester.state(find.byType(NotesHomePage)) as dynamic;
      st.debugConfigureCloud(
        endpoint: 'https://example.workers.dev',
        token: 'test',
      );
      final ids = <String>[];
      var succeeds = false;
      CloudTranscriptionProvider.debugPostOverride =
          (url, token, id, bytes) async {
            ids.add(id);
            final saved = await NoteStore(dir: dir).load();
            expect(saved.single.speechRequestId, id);
            return TranscriptResult(
              status: succeeds
                  ? TranscriptionStatus.done
                  : TranscriptionStatus.failed,
              providerId: 'cloud',
              text: succeeds ? 'new words' : '',
              error: 'test failure',
            );
          };
      await tester.runAsync(() async {
        await st.debugTranscribe(note);
        final first = note.speechRequestId;
        expect(first, startsWith('speech-'));
        expect(note.transcript, 'old words');
        // A new default must not change the language of an existing job.
        st.debugConfigureCloud(
          endpoint: 'https://example.workers.dev',
          token: 'test',
          language: 'te',
        );
        succeeds = true;
        await st.retryCloudQueue();
        expect(note.speechRequestLanguage, 'auto');
        expect(ids, [first, first]);
        expect(st.cloudStatesDebug, isEmpty);
        await st.debugTranscribe(note);
        expect(ids.last, isNot(first));
        expect(note.speechRequestLanguage, 'te');
        expect(note.previousTranscripts, contains('old words'));
      });
    },
  );

  test('declares itself as not local-only', () {
    final p = make();
    expect(p.isLocalOnly, isFalse);
    expect(p.id, 'cloud');
  });

  test('a missing audio file fails without touching the network', () async {
    final r = await make().transcribe('${dir.path}/gone.wav');
    expect(r.status, TranscriptionStatus.failed);
    expect(r.error, contains('missing'));
  });

  test('a 200 done answer returns the transcript', () async {
    Uri? seenUrl;
    String? seenToken;
    CloudTranscriptionProvider.debugPostOverride =
        (url, token, noteId, bytes) async {
          seenUrl = url;
          seenToken = token;
          return const TranscriptResult(
            status: TranscriptionStatus.done,
            providerId: 'cloud',
            text: 'Person 1: leaf spot on cotton',
          );
        };
    final r = await make().transcribe(audioPath);
    expect(r.status, TranscriptionStatus.done);
    expect(r.text, contains('leaf spot'));
    expect(seenUrl.toString(), 'https://example.workers.dev/v1/transcribe');
    expect(seenToken, 'tok-123');
  });

  test('a pending answer stays pending - never a fake transcript', () async {
    CloudTranscriptionProvider.debugPostOverride =
        (url, token, noteId, bytes) async => const TranscriptResult(
          status: TranscriptionStatus.pending,
          providerId: 'cloud',
        );
    final r = await make().transcribe(audioPath);
    expect(r.status, TranscriptionStatus.pending);
    expect(r.text, isEmpty);
  });

  test('a server failure carries the error for the retry queue', () async {
    CloudTranscriptionProvider.debugPostOverride =
        (url, token, noteId, bytes) async => const TranscriptResult(
          status: TranscriptionStatus.failed,
          providerId: 'cloud',
          error: 'No connection. The app will retry; the recording is safe.',
        );
    final r = await make().transcribe(audioPath);
    expect(r.status, TranscriptionStatus.failed);
    expect(r.error, isNotEmpty);
  });

  test('response parsing: done, pending, error, garbage', () {
    final p = make();
    final done = p.testParse(200, '{"status":"done","text":"hello"}');
    expect(done.status, TranscriptionStatus.done);
    expect(done.text, 'hello');
    final pending = p.testParse(202, '{"status":"pending"}');
    expect(pending.status, TranscriptionStatus.pending);
    final unauth = p.testParse(401, '{"status":"failed","error":"bad token"}');
    expect(unauth.status, TranscriptionStatus.failed);
    expect(unauth.error, 'bad token');
    final garbage = p.testParse(500, '<html>oops</html>');
    expect(garbage.status, TranscriptionStatus.failed);
  });

  test('speaker labels and fallback metadata survive the cloud response', () {
    final p = make();
    final labelled = p.testParse(
      200,
      '{"status":"done","text":"Person 1: crop\\nPerson 2: water","speakers":true,"engine":"nova-3"}',
    );
    expect(labelled.speakersSeparated, isTrue);
    expect(labelled.text, contains('Person 2: water'));
    final fallback = p.testParse(
      200,
      '{"status":"done","text":"crop water","speakers":false,"engine":"whisper-large-v3-turbo"}',
    );
    expect(fallback.speakersSeparated, isFalse);
    expect(fallback.engine, 'whisper-large-v3-turbo');
  });

  testWidgets(
    'an existing off-mode recording can transcribe after linking without rerecording',
    (tester) async {
      final note = Note(
        id: 'existing-off',
        createdAt: DateTime(2026, 11, 12),
        type: 'Field Visit',
        audioPath: audioPath,
        durationSec: 13,
      );
      await tester.pumpWidget(
        MaterialApp(home: NotesHomePage(debugNotes: [note])),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Notes'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('note-card-existing-off')));
      await tester.pumpAndSettle();
      expect(find.text('Transcribe now'), findsNothing);
      await tester.scrollUntilVisible(
        find.textContaining('Transcription is off'),
        100,
        scrollable: find.byWidgetPredicate(
          (w) => w is Scrollable && w.restorationId != 'editable',
        ),
      );
      await tester.pumpAndSettle();
      // Off-status shows guidance, never transcript content or a dead
      // transcribe action.
      expect(
        find.text('Transcription is off. Open Settings to choose a provider.'),
        findsOneWidget,
      );
      await tester.tap(find.byTooltip('Back to notes'));
      await tester.pumpAndSettle();
      final st = tester.state(find.byType(NotesHomePage)) as dynamic;
      st.debugConfigureCloud(
        endpoint: 'https://example.workers.dev',
        token: 'test-token',
      );
      String? seenId;
      CloudTranscriptionProvider.debugPostOverride =
          (url, token, noteId, bytes) async {
            seenId = noteId;
            return const TranscriptResult(
              status: TranscriptionStatus.done,
              providerId: 'cloud',
              text: 'Person 1: crop',
              speakersSeparated: true,
              engine: 'nova-3',
            );
          };
      await tester.tap(find.byKey(const Key('note-card-existing-off')));
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(
        find.text('Transcribe now'),
        100,
        scrollable: find.byWidgetPredicate(
          (w) => w is Scrollable && w.restorationId != 'editable',
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Transcribe now'), findsOneWidget);
      await tester.runAsync(() async {
        await tester.ensureVisible(
          find.text('Transcribe now', skipOffstage: false),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('Transcribe now'));
        await Future<void>.delayed(const Duration(milliseconds: 50));
      });
      await tester.pumpAndSettle();
      expect(seenId, startsWith('speech-'));
      expect(seenId, note.speechRequestId);
      expect(note.audioPath, audioPath);
      expect(note.transcript, 'Person 1: crop');
      expect(note.speakersSeparated, isTrue);
      final loaded = await tester.runAsync(() => NoteStore(dir: dir).load());
      expect(loaded!.single.originalTranscript, 'Person 1: crop');
    },
  );

  test('upload queue survives a reload and clears on completion', () async {
    final store = UploadQueueStore(dir: dir);
    await store.save({'n1': 'pending', 'n2': 'some error'});
    final reloaded = UploadQueueStore(dir: dir);
    final states = await reloaded.load();
    expect(states, {'n1': 'pending', 'n2': 'some error'});
    states.remove('n1');
    await reloaded.save(states);
    expect(await UploadQueueStore(dir: dir).load(), {'n2': 'some error'});
  });

  test('a corrupt queue file loads as empty, never crashes', () async {
    File('${dir.path}/upload_queue.json').writeAsStringSync('{broken');
    expect(await UploadQueueStore(dir: dir).load(), isEmpty);
  });

  testWidgets(
    'pending tap is not re-sent; retry persists transcript before clearing queue',
    (WidgetTester tester) async {
      var posts = 0;
      CloudTranscriptionProvider.debugPostOverride =
          (url, token, noteId, bytes) async {
            posts++;
            expect(noteId, 'q1');
            return const TranscriptResult(
              status: TranscriptionStatus.done,
              providerId: 'cloud',
              text: 'Person 1: words',
              summary: 'Leaf spot; spray planned.',
            );
          };
      final note = Note(
        id: 'q1',
        createdAt: DateTime(2026, 11, 11, 9, 0),
        type: 'Field Visit',
        audioPath: audioPath,
        durationSec: 60,
      );
      await tester.pumpWidget(
        MaterialApp(home: NotesHomePage(debugNotes: [note])),
      );
      await tester.pumpAndSettle();
      final st = tester.state(find.byType(NotesHomePage)) as dynamic;
      st.debugConfigureCloud(
        endpoint: 'https://example.workers.dev',
        token: 'tok-123',
        states: {'q1': 'pending'},
      );

      final sent = <String>[];
      FieldNotesNotifications.debugSink = (title, body) =>
          sent.add('$title|$body');
      // Real file I/O + the provider await need the real event loop, not the
      // fake-async test zone.
      await tester.runAsync(() async {
        // Idempotency: asking again while pending must not post twice.
        await st.debugTranscribe(note);
        expect(posts, 0);
        expect(st.cloudStatesDebug['q1'], 'pending');

        // Retry: one post, transcript + summary saved, queue cleared, and the
        // user (who was not watching) is told the transcript is ready.
        await st.retryCloudQueue();
        expect(posts, 1);
        expect(st.cloudStatesDebug, isEmpty);
        final persisted = await NoteStore(dir: dir).load();
        expect(persisted.single.transcript, 'Person 1: words');
      });
      expect(sent.length, 1);
      expect(sent.single, startsWith('Transcript ready|'));
      expect(sent.single, isNot(contains('Leaf spot; spray planned.')));
      FieldNotesNotifications.debugSink = null;
      expect(note.transcript, 'Person 1: words');
      expect(note.originalTranscript, 'Person 1: words');
      expect(note.summary, '');
    },
  );

  testWidgets('retry drops queue entries for deleted notes, keeps failures', (
    WidgetTester tester,
  ) async {
    CloudTranscriptionProvider.debugPostOverride =
        (url, token, noteId, bytes) async => const TranscriptResult(
          status: TranscriptionStatus.failed,
          providerId: 'cloud',
          error: 'No connection. The app will retry; the recording is safe.',
        );
    final note = Note(
      id: 'keep1',
      createdAt: DateTime(2026, 11, 11, 9, 0),
      type: 'Field Visit',
      audioPath: audioPath,
      durationSec: 60,
    );
    await tester.pumpWidget(
      MaterialApp(home: NotesHomePage(debugNotes: [note])),
    );
    await tester.pumpAndSettle();
    final st = tester.state(find.byType(NotesHomePage)) as dynamic;
    st.debugConfigureCloud(
      endpoint: 'https://example.workers.dev',
      token: 'tok-123',
      states: {'keep1': 'pending', 'gone1': 'pending'},
    );

    await tester.runAsync(() async {
      await st.retryCloudQueue();
      // Failed note stays queued for the next retry; the deleted note's
      // entry is dropped so the queue cannot grow forever.
      expect(st.cloudStatesDebug.keys, ['keep1']);
      expect(st.cloudStatesDebug['keep1'], contains('retry'));
    });
  });

  test('the provider forwards the note id as the idempotency key', () async {
    String? seenNoteId;
    CloudTranscriptionProvider.debugPostOverride =
        (url, token, noteId, bytes) async {
          seenNoteId = noteId;
          return const TranscriptResult(
            status: TranscriptionStatus.done,
            providerId: 'cloud',
            text: 'ok',
          );
        };
    final p = make()..noteId = 'note-42';
    final r = await p.transcribe(audioPath);
    expect(r.status, TranscriptionStatus.done);
    expect(seenNoteId, 'note-42');
  });

  test('the real request path sends Authorization and X-Note-Id', () async {
    final captured = <String, String>{};
    final p = CloudTranscriptionProvider(
      endpoint: 'https://example.workers.dev',
      token: 'tok-123',
      clientFactory: () => _FakeHttpClient(captured),
    )..noteId = 'note-7';
    final r = await p.transcribe(audioPath);
    expect(r.status, TranscriptionStatus.done);
    expect(captured['authorization'], 'Bearer tok-123');
    expect(captured['x-note-id'], 'note-7');
    expect(captured['x-audio-language'], 'auto');
    // duration must NOT come from the client (server derives it)
    expect(captured.containsKey('x-audio-seconds'), isFalse);
  });
  testWidgets(
    'a 202 pending is polled for the stored result without re-upload wait',
    (WidgetTester tester) async {
      var posts = 0;
      CloudTranscriptionProvider.debugPostOverride =
          (url, token, noteId, bytes) async {
            posts++;
            if (posts == 1) {
              return const TranscriptResult(
                status: TranscriptionStatus.pending,
                providerId: 'cloud',
              );
            }
            return const TranscriptResult(
              status: TranscriptionStatus.done,
              providerId: 'cloud',
              text: 'Person 1: polled result',
              summary: 'Polled summary.',
            );
          };
      final note = Note(
        id: 'poll1',
        createdAt: DateTime(2026, 11, 11, 9, 0),
        type: 'Field Visit',
        audioPath: audioPath,
        durationSec: 60,
      );
      await tester.pumpWidget(
        MaterialApp(home: NotesHomePage(debugNotes: [note])),
      );
      await tester.pumpAndSettle();
      final st = tester.state(find.byType(NotesHomePage)) as dynamic;
      st.debugConfigureCloud(
        endpoint: 'https://example.workers.dev',
        token: 'tok-123',
      );
      final sent = <String>[];
      FieldNotesNotifications.debugSink = (title, body) => sent.add(title);
      NotesHomePage.pendingRetryDelay = const Duration(milliseconds: 150);
      try {
        await tester.runAsync(() async {
          await st.debugTranscribe(note);
          expect(posts, 1);
          expect(st.cloudStatesDebug['poll1'], 'pending');
          // no manual retry: the scheduled poll picks up the stored result
          await Future.delayed(const Duration(milliseconds: 600));
          expect(posts, greaterThanOrEqualTo(2));
          expect(st.cloudStatesDebug, isEmpty);
        });
        expect(note.transcript, 'Person 1: polled result');
        expect(note.summary, '');
        expect(sent, contains('Transcript ready'));
      } finally {
        NotesHomePage.pendingRetryDelay = const Duration(seconds: 45);
        FieldNotesNotifications.debugSink = null;
      }
    },
  );
}

/// Minimal dart:io fakes so the real request-building code runs in tests.
class _FakeHttpClient extends Fake implements HttpClient {
  _FakeHttpClient(this.captured);
  final Map<String, String> captured;
  @override
  Future<HttpClientRequest> postUrl(Uri url) async => _FakeRequest(captured);
  @override
  void close({bool force = false}) {}
}

class _FakeRequest extends Fake implements HttpClientRequest {
  _FakeRequest(Map<String, String> captured) : headers = _FakeHeaders(captured);
  @override
  final HttpHeaders headers;
  @override
  void add(List<int> data) {}
  @override
  Future<HttpClientResponse> close() async => _FakeResponse();
}

class _FakeHeaders extends Fake implements HttpHeaders {
  _FakeHeaders(this.map);
  final Map<String, String> map;
  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) =>
      map[name.toLowerCase()] = '$value';
}

class _FakeResponse extends Fake implements HttpClientResponse {
  @override
  int get statusCode => 200;
  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int>)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) {
    return Stream<List<int>>.fromIterable([
      utf8.encode(
        '{"status":"done","text":"Person 1: ok","summary":"","speakers":true}',
      ),
    ]).listen(onData, onError: onError, onDone: onDone);
  }
}
