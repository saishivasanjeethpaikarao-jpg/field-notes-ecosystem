import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:field_notes/cloud_audio_segments.dart';
import 'package:field_notes/wav.dart';

Future<File> sparseWav(Directory dir, int frames, {int rate = 16000}) async {
  final p = File('${dir.path}/source.wav');
  final head = Uint8List(44);
  final b = ByteData.sublistView(head);
  void tag(int o, String s) => head.setRange(o, o + s.length, s.codeUnits);
  tag(0, 'RIFF');
  b.setUint32(4, 36 + frames * 2, Endian.little);
  tag(8, 'WAVE');
  tag(12, 'fmt ');
  b.setUint32(16, 16, Endian.little);
  b.setUint16(20, 1, Endian.little);
  b.setUint16(22, 1, Endian.little);
  b.setUint32(24, rate, Endian.little);
  b.setUint32(28, rate * 2, Endian.little);
  b.setUint16(32, 2, Endian.little);
  b.setUint16(34, 16, Endian.little);
  tag(36, 'data');
  b.setUint32(40, frames * 2, Endian.little);
  final f = await p.open(mode: FileMode.write);
  await f.writeFrom(head);
  await f.truncate(44 + frames * 2);
  // Temporary race diagnostic: magic token at the tail, so a later reader can
  // tell our exact write apart from a replaced or partially-persisted file.
  await f.setPosition(44 + frames * 2 - 16);
  await f.writeFrom(sparseWavMagic);
  await f.close();
  return p;
}

/// Temporary race diagnostic: tail marker written by sparseWav.
final Uint8List sparseWavMagic = Uint8List.fromList(
  'FNSPARSEMAGIC777'.codeUnits,
);

void main() {
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('fn_segments'));
  tearDown(() => dir.deleteSync(recursive: true));
  test(
    'one hour preserved in13bounded segments, not a five-minute recording cap',
    () async {
      final file = await sparseWav(dir, 3600 * 16000);
      final plan = await CloudWavePlan.open(file.path);
      final parts = plan.segments();
      expect(plan.durationSeconds, 3600);
      expect(parts.length, 13);
      expect(parts.first.startFrame, 0);
      expect(parts.last.endFrame, 3600 * 16000);
      for (var i = 0; i < parts.length; i++) {
        expect(parts[i].frameCount, lessThanOrEqualTo(300 * 16000));
        if (i > 0)
          expect(parts[i - 1].endFrame - parts[i].startFrame, 2 * 16000);
      }
      final bytes = await plan.readSegment(parts[6]);
      expect(bytes.length, 9600044);
      expect(readWaveBytes(bytes).samples.length, 300 * 16000);
      expect(await file.length(), 115200044);
    },
  );
  test(
    'two-hour note has no dropped tail and can span allowance days',
    () async {
      final p = await CloudWavePlan.open(
        (await sparseWav(dir, 7200 * 16000)).path,
      );
      expect(p.segments().length, 25);
      expect(p.segments().last.endSeconds, 7200);
    },
  );
  test('short final segment retains every frame', () async {
    final p = await CloudWavePlan.open(
      (await sparseWav(dir, 300 * 16000 + 7)).path,
    );
    expect(p.segments().length, 2);
    expect(p.segments().last.frameCount, 32007);
  });
  test('one five-minute recording is one request', () async {
    final p = await CloudWavePlan.open(
      (await sparseWav(dir, 300 * 16000)).path,
    );
    expect(p.segments().length, 1);
  });
  test(
    'reject malformed and unsupported rates without changing source',
    () async {
      final file = await sparseWav(dir, 16000, rate: 48000);
      expect(() => CloudWavePlan.open(file.path), throwsFormatException);
      final f = await file.open(mode: FileMode.append);
      await f.truncate(20);
      await f.close();
      expect(() => CloudWavePlan.open(file.path), throwsFormatException);
    },
  );
  test(
    'reject invalid segment and detect truncated original on read',
    () async {
      final file = await sparseWav(dir, 16000);
      final p = await CloudWavePlan.open(file.path);
      expect(
        () => p.readSegment(const AudioSegment(0, 0, 999999999)),
        throwsFormatException,
      );
      final f = await file.open(mode: FileMode.append);
      await f.truncate(50);
      await f.close();
      expect(() => p.readSegment(p.segments().first), throwsFormatException);
    },
  );
}
