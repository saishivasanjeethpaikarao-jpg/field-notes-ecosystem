import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import 'cloud_audio_segments.dart';
import 'speaker_segments.dart';

class LocalVoiceSpan {
  const LocalVoiceSpan(
    this.start,
    this.end,
    this.localSpeaker, {
    this.embedding,
  });
  final double start, end;
  final int localSpeaker;
  final List<double>? embedding;
}

/// At most 47 seconds/752k float frames in Dart/native, never a 5-hour array.
/// Native labels are local to each part; acoustic references map them globally.
Future<List<SpeakerSpan>> analyzeSpeakerWindows({
  required String path,
  required Directory checkpoints,
  required String modelKey,
  required Future<List<LocalVoiceSpan>> Function(Float32List samples) analyze,
  Future<void> Function(int done, int total)? progress,
}) async {
  const window = 45 * 16000, overlap = 2 * 16000;
  final plan = await CloudWavePlan.open(path),
      source = (await sha256.bind(File(path).openRead()).first).toString();
  final prefix = sha256.convert(utf8.encode(path)).toString();
  final identity = sha256
      .convert(utf8.encode('$source:$modelKey:global-voice-v1'))
      .toString();
  await checkpoints.create(recursive: true);
  final checkpoint = File('${checkpoints.path}/speaker-$prefix-$identity.json');
  final total = (plan.frames + window - 1) ~/ window;
  var completed = 0;
  var spans = <SpeakerSpan>[];
  var bank = VoiceBank();
  if (await checkpoint.exists()) {
    final j =
        jsonDecode(await checkpoint.readAsString()) as Map<String, dynamic>;
    if (j['source'] != source ||
        j['model'] != modelKey ||
        j['frames'] != plan.frames ||
        j['total'] != total)
      throw const FormatException(
        'Speaker checkpoint does not match the original.',
      );
    completed = j['completed'] as int;
    spans = (j['spans'] as List)
        .map((x) => SpeakerSpan.fromJson(Map<String, dynamic>.from(x as Map)))
        .toList();
    bank = VoiceBank(
      references: (j['voices'] as List)
          .map((v) => (v as List).map((x) => (x as num).toDouble()).toList())
          .toList(),
    );
    if (completed < 0 || completed > total)
      throw const FormatException('Invalid speaker progress.');
  }
  final f = await File(path).open();
  try {
    for (var i = completed; i < total; i++) {
      await progress?.call(i, total);
      final start = i * window,
          count = min(window + overlap, plan.frames - start);
      await f.setPosition(plan.dataOffset + start * 2);
      final bytes = await f.read(count * 2);
      if (bytes.length != count * 2)
        throw const FormatException('Audio changed during speaker analysis.');
      final samples = Float32List(count), data = ByteData.sublistView(bytes);
      for (var k = 0; k < count; k++) {
        samples[k] = data.getInt16(k * 2, Endian.little) / 32768;
      }
      final raw = await analyze(samples);
      // Recheck pause/deletion before writing any acoustic references.
      await progress?.call(i, total);
      if (!await File(path).exists())
        throw StateError("Original recording was removed.");
      final ids = <int, int?>{};
      for (final id in raw.map((x) => x.localSpeaker).toSet()) {
        final candidates =
            raw
                .where((x) => x.localSpeaker == id && x.embedding != null)
                .toList()
              ..sort((a, b) => (b.end - b.start).compareTo(a.end - a.start));
        ids[id] = candidates.isEmpty
            ? null
            : bank.matchOrAdd(candidates.first.embedding!);
      }
      final stop = min(window, plan.frames - start) / 16000;
      for (final s in raw) {
        if (!s.start.isFinite ||
            !s.end.isFinite ||
            s.end <= s.start ||
            s.start < 0 ||
            s.end > count / 16000 + .1)
          throw const FormatException('Invalid speaker segment.');
        if (s.start >= stop) continue;
        final overlapping = raw.any(
          (other) =>
              !identical(other, s) &&
              other.localSpeaker != s.localSpeaker &&
              min(s.end, other.end) - max(s.start, other.start) > .05,
        );
        spans.add(
          SpeakerSpan(
            start: start / 16000 + s.start,
            end: start / 16000 + min(s.end, stop),
            speaker: overlapping ? null : ids[s.localSpeaker],
            overlap: overlapping,
          ),
        );
      }
      final temp = File('${checkpoint.path}.tmp');
      await temp.writeAsString(
        jsonEncode({
          'source': source,
          'model': modelKey,
          'frames': plan.frames,
          'total': total,
          'completed': i + 1,
          'spans': spans.map((x) => x.toJson()).toList(),
          'voices': bank.references,
        }),
        flush: true,
      );
      await temp.rename(checkpoint.path);
    }
    if ((await sha256.bind(File(path).openRead()).first).toString() != source)
      throw const FormatException('Original changed during speaker analysis.');
    await progress?.call(total, total);
    await checkpoint.delete();
    return spans..sort((a, b) => a.start.compareTo(b.start));
  } finally {
    await f.close();
  }
}

Future<void> discardSpeakerProgress(String path, Directory checkpoints) async {
  if (!await checkpoints.exists()) return;
  final prefix = 'speaker-${sha256.convert(utf8.encode(path))}-';
  await for (final f in checkpoints.list()) {
    if (f is File && f.uri.pathSegments.last.startsWith(prefix))
      await f.delete();
  }
}
