// Bounded, resumable local decoding. No network calls and no original writes.
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import 'cloud_audio_segments.dart';

const localChunkFrames = 25 * 16000;
Future<String> decodeLocalRecording({
  required String path,
  required Directory checkpoints,
  required String modelKey,
  required Future<String> Function(Float32List samples) decode,
  Future<void> Function(int completed, int total)? onProgress,
}) async {
  final plan = await CloudWavePlan.open(path);
  final source = (await sha256.bind(File(path).openRead()).first).toString();
  final key = sha256
      .convert(utf8.encode('$source:$modelKey:local25-v1'))
      .toString();
  await checkpoints.create(recursive: true);
  final prefix = sha256.convert(utf8.encode(path)).toString();
  final checkpoint = File('${checkpoints.path}/local-$prefix-$key.json');
  final total = (plan.frames + localChunkFrames - 1) ~/ localChunkFrames;
  var texts = <String>[];
  if (await checkpoint.exists()) {
    final saved = jsonDecode(await checkpoint.readAsString()) as Map;
    if (saved['source'] != source ||
        saved['model'] != modelKey ||
        saved['frames'] != plan.frames ||
        saved['total'] != total) {
      throw const FormatException(
        'Local progress does not match this recording. Original audio is kept.',
      );
    }
    texts = List<String>.from(saved['texts'] as List);
    if (texts.length > total)
      throw const FormatException('Invalid local progress.');
  }
  await onProgress?.call(texts.length, total);
  final f = await File(path).open();
  try {
    for (var i = texts.length; i < total; i++) {
      final start = i * localChunkFrames;
      final count = min(localChunkFrames, plan.frames - start);
      await f.setPosition(plan.dataOffset + start * 2);
      final bytes = await f.read(count * 2);
      if (bytes.length != count * 2)
        throw const FormatException('Recording changed during transcription.');
      final b = ByteData.sublistView(bytes);
      final samples = Float32List(count);
      for (var j = 0; j < count; j++) {
        samples[j] = b.getInt16(j * 2, Endian.little) / 32768.0;
      }
      // Every original frame belongs to one chunk; no tail is discarded.
      final text = await decode(samples);
      texts.add(text.trim());
      final tmp = File('${checkpoint.path}.tmp');
      await tmp.writeAsString(
        jsonEncode({
          'source': source,
          'model': modelKey,
          'frames': plan.frames,
          'total': total,
          'texts': texts,
        }),
        flush: true,
      );
      await tmp.rename(checkpoint.path);
      await onProgress?.call(texts.length, total);
    }
  } catch (e) {
    throw StateError(
      'Local transcription incomplete (${texts.length}/$total parts saved). Retry to resume. Original audio is kept. $e',
    );
  } finally {
    await f.close();
  }
  final after = (await sha256.bind(File(path).openRead()).first).toString();
  if (after != source)
    throw const FormatException(
      'Recording changed. No complete transcript produced.',
    );
  if (texts.length != total) throw StateError('Incomplete local transcript.');
  final result = texts.where((x) => x.isNotEmpty).join('\n\n');
  await checkpoint.delete();
  if (result.isEmpty) {
    throw StateError('No speech was recognized. Original audio is kept.');
  }
  return result;
}

Future<void> discardLocalProgress(
  String audioPath,
  Directory checkpoints,
) async {
  if (!await checkpoints.exists()) return;
  final prefix = 'local-${sha256.convert(utf8.encode(audioPath))}-';
  await for (final file in checkpoints.list()) {
    if (file is File && file.uri.pathSegments.last.startsWith(prefix))
      await file.delete();
  }
}
