import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:crypto/crypto.dart';
import 'package:field_notes/local_audio_job.dart';

Future<File> wave(Directory dir, int seconds) async {
  final f = File('${dir.path}/audio.wav');
  final b = ByteData(44);
  final bytes = b.buffer.asUint8List();
  void tag(int i, String s) => bytes.setRange(i, i + s.length, s.codeUnits);
  tag(0, 'RIFF');
  b.setUint32(4, 36 + seconds * 32000, Endian.little);
  tag(8, 'WAVE');
  tag(12, 'fmt ');
  b.setUint32(16, 16, Endian.little);
  b.setUint16(20, 1, Endian.little);
  b.setUint16(22, 1, Endian.little);
  b.setUint32(24, 16000, Endian.little);
  b.setUint32(28, 32000, Endian.little);
  b.setUint16(32, 2, Endian.little);
  b.setUint16(34, 16, Endian.little);
  tag(36, 'data');
  b.setUint32(40, seconds * 32000, Endian.little);
  final r = await f.open(mode: FileMode.write);
  await r.writeFrom(bytes);
  await r.truncate(44 + seconds * 32000);
  await r.close();
  // Fail fast at the write if the header did not land, instead of surfacing
  // deep inside decode as a WAV-conversion error (seen as a flake under
  // full-suite load).
  final check = await f.open(mode: FileMode.read);
  final head = await check.read(12);
  await check.close();
  if (String.fromCharCodes(head.sublist(0, 4)) != 'RIFF' ||
      String.fromCharCodes(head.sublist(8, 12)) != 'WAVE') {
    throw StateError('wave fixture header not readable after write: $head');
  }
  return f;
}

void main() {
  late Directory dir;
  setUp(() async {
    dir = await Directory.systemTemp.createTemp('local-long-');
  });
  tearDown(() async {
    await dir.delete(recursive: true);
  });
  test('full three hours decoded in bounded parts, no tail loss or original writes', () async {
    final f = await wave(dir, 10800);
    final before = await sha256.bind(f.openRead()).first;
    var frames = 0, calls = 0, maxFrames = 0;
    final text = await decodeLocalRecording(
      path: f.path,
      checkpoints: Directory('${dir.path}/jobs'),
      modelKey: 'tiny:auto',
      decode: (samples) async {
        frames += samples.length;
        calls++;
        if (samples.length > maxFrames) maxFrames = samples.length;
        return 'part$calls';
      },
    );
    expect(frames, 10800 * 16000);
    expect(calls, 432);
    expect(maxFrames, 25 * 16000);
    expect(text, contains('part432'));
    expect(await sha256.bind(f.openRead()).first, before);
  }, timeout: Timeout(Duration(minutes: 3)));
  test(
    'failure is incomplete and successful parts resume without decoding twice',
    () async {
      final f = await wave(dir, 61);
      final jobs = Directory('${dir.path}/jobs');
      var calls = 0;
      await expectLater(
        decodeLocalRecording(
          path: f.path,
          checkpoints: jobs,
          modelKey: 'tiny:te',
          decode: (s) async {
            calls++;
            if (calls == 2) throw StateError('interruption');
            return 'first';
          },
        ),
        throwsA(predicate((e) => e.toString().contains('incomplete (1/3'))),
      );
      var resumed = 0;
      final text = await decodeLocalRecording(
        path: f.path,
        checkpoints: jobs,
        modelKey: 'tiny:te',
        decode: (s) async {
          resumed++;
          return 'rest$resumed';
        },
      );
      expect(resumed, 2);
      expect(text, 'first\n\nrest1\n\nrest2');
      var changedLanguageCalls = 0;
      await decodeLocalRecording(
        path: f.path,
        checkpoints: jobs,
        modelKey: 'tiny:hi',
        decode: (s) async {
          changedLanguageCalls++;
          return 'hindi';
        },
      );
      expect(changedLanguageCalls, 3);
    },
  );
  test('empty output cannot be labeled a completed transcript', () async {
    final f = await wave(dir, 1);
    await expectLater(
      decodeLocalRecording(
        path: f.path,
        checkpoints: Directory('${dir.path}/jobs'),
        modelKey: 'base:auto',
        decode: (s) async => '',
      ),
      throwsStateError,
    );
  });
  test(
    'deleting progress clears every checkpoint for that audio only',
    () async {
      final f = await wave(dir, 61);
      final jobs = Directory('${dir.path}/jobs');
      var calls = 0;
      await expectLater(
        decodeLocalRecording(
          path: f.path,
          checkpoints: jobs,
          modelKey: 'tiny:auto',
          decode: (s) async {
            if (++calls == 2) throw StateError('stop');
            return 'part';
          },
        ),
        throwsStateError,
      );
      expect(await jobs.list().length, 1);
      await discardLocalProgress(f.path, jobs);
      expect(await jobs.list().length, 0);
    },
  );
  test('truncated audio fails before claiming a transcript', () async {
    final f = await wave(dir, 61);
    final out = await f.open(mode: FileMode.append);
    await out.truncate(100);
    await out.close();
    var calls = 0;
    await expectLater(
      decodeLocalRecording(
        path: f.path,
        checkpoints: Directory('${dir.path}/jobs'),
        modelKey: 'tiny:auto',
        decode: (s) async {
          calls++;
          return 'part';
        },
      ),
      throwsFormatException,
    );
    expect(calls, 0);
  });
  test('missing original cannot decode or return cached completion', () async {
    var calls = 0;
    await expectLater(
      decodeLocalRecording(
        path: '${dir.path}/missing.wav',
        checkpoints: Directory('${dir.path}/jobs'),
        modelKey: 'tiny:auto',
        decode: (s) async {
          calls++;
          return 'partial';
        },
      ),
      throwsA(isA<FileSystemException>()),
    );
    expect(calls, 0);
  });
}
