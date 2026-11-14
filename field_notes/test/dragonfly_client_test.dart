import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:field_notes/dragonfly_transcription.dart';
import 'package:field_notes/transcription.dart';

import 'cloud_audio_segments_test.dart' show sparseWav;

void main() {
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('dragonfly_mock'));
  tearDown(() {
    DragonflyTranscriptionProvider.debugRequest = null;
    dir.deleteSync(recursive: true);
  });
  DragonflyTranscriptionProvider p({
    bool consent = true,
    String language = 'auto',
  }) => DragonflyTranscriptionProvider(
    enabled: true,
    consentAccepted: consent,
    endpoint: 'https://mock.invalid',
    token: 'mock',
    noteId: 'n1',
    language: language,
    directory: dir,
  );
  test(
    'even enabled client requires separate consent before file read',
    () async {
      var calls = 0;
      DragonflyTranscriptionProvider.debugRequest = (a, b, c) async {
        calls++;
        return {};
      };
      final r = await p(consent: false).transcribe('/absent');
      expect(r.error, contains('separate consent'));
      expect(calls, 0);
    },
  );
  test('long recording is not split truncated or uploaded', () async {
    final f = await sparseWav(dir, 91 * 16000);
    var calls = 0;
    DragonflyTranscriptionProvider.debugRequest = (a, b, c) async {
      calls++;
      return {};
    };
    expect((await p().transcribe(f.path)).error, contains('up to 90 seconds'));
    expect(calls, 0);
    expect(await f.exists(), true);
  });
  test('pending then restart polls only; completed text cached', () async {
    final f = await sparseWav(dir, 16000);
    final paths = <String>[];
    DragonflyTranscriptionProvider.debugRequest = (path, h, b) async {
      paths.add(path);
      if (path == 'transcribe') {
        expect(b, isNotNull);
        return {'status': 'pending'};
      }
      expect(b, isNull);
      return {
        'status': 'done',
        'engine': 'balasriharsha/dragonfly',
        'revision': 'd84fdaeaf6d2c63e57f87f57f9de7c2648938ce6',
        'text': 'sample words',
      };
    };
    expect((await p().transcribe(f.path)).status, TranscriptionStatus.pending);
    expect((await p(language: 'te').transcribe(f.path)).text, 'sample words');
    expect((await p().transcribe(f.path)).text, 'sample words');
    expect(paths, ['transcribe', 'status']);
  });
  test('unknown network outcome never uploads again', () async {
    final f = await sparseWav(dir, 16000);
    final paths = <String>[];
    DragonflyTranscriptionProvider.debugRequest = (path, h, b) async {
      paths.add(path);
      throw const SocketException('mock');
    };
    await p().transcribe(f.path);
    await p().transcribe(f.path);
    expect(paths, ['transcribe', 'status']);
  });
  test(
    'wrong model response stays unconfirmed and does not overwrite audio',
    () async {
      final f = await sparseWav(dir, 16000);
      DragonflyTranscriptionProvider.debugRequest = (path, h, b) async => {
        'status': 'done',
        'engine': 'other',
        'text': 'bad',
      };
      final r = await p().transcribe(f.path);
      expect(r.status, TranscriptionStatus.failed);
      expect(r.text, isEmpty);
      expect(await f.exists(), true);
    },
  );
  test('account change cannot poll or reuse previous manifest', () async {
    final f = await sparseWav(dir, 16000);
    var calls = 0;
    DragonflyTranscriptionProvider.debugRequest = (a, b, c) async {
      calls++;
      return {'status': 'pending'};
    };
    await p().transcribe(f.path);
    final other = DragonflyTranscriptionProvider(
      enabled: true,
      consentAccepted: true,
      endpoint: 'https://mock.invalid',
      token: 'different-account',
      noteId: 'n1',
      directory: dir,
    );
    final r = await other.transcribe(f.path);
    expect(r.error, contains('original account'));
    expect(calls, 1);
  });
  test('revoked live access stops request even with saved consent', () async {
    final f = await sparseWav(dir, 16000);
    var calls = 0;
    DragonflyTranscriptionProvider.debugRequest = (a, b, c) async {
      calls++;
      return {};
    };
    final provider = DragonflyTranscriptionProvider(
      enabled: true,
      consentAccepted: true,
      endpoint: 'https://mock.invalid',
      token: 'mock',
      noteId: 'n1',
      directory: dir,
      accessStillAllowed: () => false,
    );
    expect(
      (await provider.transcribe(f.path)).status,
      TranscriptionStatus.failed,
    );
    expect(calls, 0);
  });
  test('access removed during preparation does not upload', () async {
    final f = await sparseWav(dir, 16000);
    var allowed = true, calls = 0;
    DragonflyTranscriptionProvider.debugRequest = (a, b, c) async {
      calls++;
      return {};
    };
    final provider = DragonflyTranscriptionProvider(
      enabled: true,
      consentAccepted: true,
      endpoint: 'https://mock.invalid',
      token: 'mock',
      noteId: 'n1',
      directory: dir,
      accessStillAllowed: () => allowed,
      onProgress: (_) {
        allowed = false;
      },
    );
    expect(
      (await provider.transcribe(f.path)).error,
      contains('access changed'),
    );
    expect(calls, 0);
  });
  test('same installation credential cannot reuse jobs after account reconnect scope changes', () async {
    final f = await sparseWav(dir, 16000);
    var calls = 0;
    DragonflyTranscriptionProvider.debugRequest = (a, b, c) async {
      calls++;
      return {'status': 'pending'};
    };
    await p().transcribe(f.path);
    final next = DragonflyTranscriptionProvider(
      enabled: true,
      consentAccepted: true,
      endpoint: 'https://mock.invalid',
      token: 'mock',
      noteId: 'n1',
      directory: dir,
      bindingScope: 'new-account-connection',
    );
    expect((await next.transcribe(f.path)).error, contains('original account'));
    expect(calls, 1);
  });
  test(
    'explicit no-upload quota pause keeps same recording retryable',
    () async {
      final f = await sparseWav(dir, 16000);
      final paths = <String>[];
      DragonflyTranscriptionProvider.debugRequest = (path, h, b) async {
        paths.add(path);
        if (paths.length == 1)
          return {
            'status': 'paused-before-upload',
            'error': 'Capacity paused. No audio sent to Hugging Face.',
          };
        return {'status': 'pending'};
      };
      expect((await p().transcribe(f.path)).error, contains('Capacity paused'));
      expect(await f.exists(), true);
      await p().transcribe(f.path);
      await p().transcribe(f.path);
      expect(paths, ['transcribe', 'transcribe', 'status']);
    },
  );
}
