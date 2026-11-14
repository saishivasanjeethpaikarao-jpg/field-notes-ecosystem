import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:field_notes/speaker_segments.dart';
import 'package:field_notes/speaker_job.dart';

void main() {
  test('global acoustic identity ignores chunk-local labels; ambiguous matches remain uncertain', () {
    final b = VoiceBank();
    expect(b.matchOrAdd([1, 0, 0]), 1);
    expect(b.matchOrAdd([0, 1, 0]), 2);
    expect(b.matchOrAdd([.99, .01, 0]), 1);
    expect(b.matchOrAdd([.7, .7, 0]), isNull);
    expect(b.references.length, 2);
    expect(b.matchOrAdd([0, 0, 1]), 3);
    expect(b.matchOrAdd([double.nan, 0, 0]), isNull);
  });
  test('VTT labels attach only to matching original words and unambiguous audio coverage', () {
    const vtt =
        'WEBVTT\n\n00:00:00.000 --> 00:00:02.000\nHello రైతు\n\n00:00:02.000 --> 00:00:04.000\nनमस्ते hello\n';
    final spans = [
      const SpeakerSpan(start: 0, end: 2, speaker: 1),
      const SpeakerSpan(start: 2, end: 4, speaker: 2),
    ];
    final labelled = labelTimedTranscript(
      'Hello రైతు नमस्ते hello',
      vtt,
      spans,
    );
    expect(labelled, contains('Person 1'));
    expect(labelled, contains('Person 2'));
    expect(labelTimedTranscript('Edited words', vtt, spans), isNull);
    expect(
      labelTimedTranscript('Hello రైతు नमस्ते hello', vtt, [
        const SpeakerSpan(start: 0, end: 4, speaker: null),
      ]),
      isNot(contains('Person')),
    );
  });
  test('mixed-speaker cue is not falsely assigned a single speaker', () {
    final text = labelTimedTranscript(
      'hello there',
      '00:00:00.000 --> 00:00:02.000\nhello there\n',
      [
        const SpeakerSpan(start: 0, end: 1, speaker: 1),
        const SpeakerSpan(start: 1, end: 2, speaker: 2),
      ],
    );
    expect(text, startsWith('Speaker uncertain'));
  });
  test('bounded windows preserve global identity on restart and never load five hours at once', () async {
    final root = await Directory.systemTemp.createTemp('speaker-job');
    addTearDown(() => root.delete(recursive: true));
    const frames = 5 * 60 * 60 * 16000;
    final path = '${root.path}/five-hours.wav';
    final f = await File(path).open(mode: FileMode.write);
    final h = ByteData(44);
    void tag(int o, String t) {
      for (var i = 0; i < t.length; i++) h.setUint8(o + i, t.codeUnitAt(i));
    }

    tag(0, 'RIFF');
    h.setUint32(4, 36 + frames * 2, Endian.little);
    tag(8, 'WAVE');
    tag(12, 'fmt ');
    h.setUint32(16, 16, Endian.little);
    h.setUint16(20, 1, Endian.little);
    h.setUint16(22, 1, Endian.little);
    h.setUint32(24, 16000, Endian.little);
    h.setUint32(28, 32000, Endian.little);
    h.setUint16(32, 2, Endian.little);
    h.setUint16(34, 16, Endian.little);
    tag(36, 'data');
    h.setUint32(40, frames * 2, Endian.little);
    await f.writeFrom(h.buffer.asUint8List());
    await f.truncate(44 + frames * 2);
    await f.close();
    var calls = 0, maxFrames = 0;
    final checkpoints = Directory('${root.path}/progress');
    Future<List<LocalVoiceSpan>> analyze(Float32List samples) async {
      calls++;
      if (samples.length > maxFrames) maxFrames = samples.length;
      return [
        LocalVoiceSpan(
          0,
          samples.length / 16000,
          calls % 2,
          embedding: const [1, 0, 0],
        ),
      ];
    }

    await expectLater(
      analyzeSpeakerWindows(
        path: path,
        checkpoints: checkpoints,
        modelKey: 'test',
        analyze: analyze,
        progress: (done, total) async {
          if (done == 2) throw StateError('pause');
        },
      ),
      throwsStateError,
    );
    final result = await analyzeSpeakerWindows(
      path: path,
      checkpoints: checkpoints,
      modelKey: 'test',
      analyze: analyze,
    );
    expect(result.length, 400);
    expect(result.map((x) => x.speaker).toSet(), {1});
    expect(maxFrames, lessThanOrEqualTo(47 * 16000));
    expect(result.last.end, 18000);
    expect(await checkpoints.list().length, 0);
  }, timeout: const Timeout(Duration(minutes: 2)));
}
