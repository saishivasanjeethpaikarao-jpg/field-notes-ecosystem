import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:sherpa_onnx/sherpa_onnx.dart' as sherpa;

import 'speaker_job.dart';
import 'speaker_segments.dart';

Future<List<SpeakerSpan>> analyzeNativeSpeakers({
  required String path,
  required String segmentation,
  required String embedding,
  required Directory checkpoints,
  Future<bool> Function(int done, int total)? onProgress,
}) async {
  final updates = ReceivePort();
  final subscription = updates.listen((message) async {
    final m = message as List;
    final reply = m[2] as SendPort;
    try {
      reply.send(await onProgress?.call(m[0] as int, m[1] as int) ?? true);
    } catch (_) {
      reply.send(false);
    }
  });
  try {
    final port = updates.sendPort;
    return await Isolate.run(
      () => _analyze(path, segmentation, embedding, checkpoints.path, port),
    );
  } finally {
    await subscription.cancel();
    updates.close();
  }
}

Future<List<SpeakerSpan>> _analyze(
  String path,
  String segmentation,
  String embedding,
  String checkpoints,
  SendPort updates,
) async {
  sherpa.initBindings();
  final diarizer = sherpa.OfflineSpeakerDiarization(
    sherpa.OfflineSpeakerDiarizationConfig(
      segmentation: sherpa.OfflineSpeakerSegmentationModelConfig(
        pyannote: sherpa.OfflineSpeakerSegmentationPyannoteModelConfig(
          model: segmentation,
        ),
        numThreads: 1,
        debug: false,
      ),
      embedding: sherpa.SpeakerEmbeddingExtractorConfig(
        model: embedding,
        numThreads: 1,
        debug: false,
      ),
      clustering: const sherpa.FastClusteringConfig(threshold: .8),
    ),
  );
  final extractor = sherpa.SpeakerEmbeddingExtractor(
    config: sherpa.SpeakerEmbeddingExtractorConfig(
      model: embedding,
      numThreads: 1,
      debug: false,
    ),
  );
  try {
    return await analyzeSpeakerWindows(
      path: path,
      checkpoints: Directory(checkpoints),
      modelKey:
          'pyannote-int8-d582f4:titanet-small-ad4a18:cluster08-bank075-v1',
      progress: (done, total) async {
        final permission = ReceivePort();
        updates.send([done, total, permission.sendPort]);
        try {
          if (await permission.first != true)
            throw StateError(
              'Speaker analysis paused. Original audio and transcript are unchanged.',
            );
        } finally {
          permission.close();
        }
      },
      analyze: (samples) async =>
          analyzeSpeakerSamples(samples, diarizer, extractor),
    );
  } finally {
    extractor.free();
    diarizer.free();
  }
}

List<LocalVoiceSpan> analyzeSpeakerSamples(
  Float32List samples,
  sherpa.OfflineSpeakerDiarization diarizer,
  sherpa.SpeakerEmbeddingExtractor extractor,
) {
  final spans = diarizer.process(samples: samples);
  final vectors = <int, List<double>?>{};
  for (final id in spans.map((s) => s.speaker).toSet()) {
    final candidates =
        spans
            .where(
              (s) =>
                  s.speaker == id &&
                  s.end - s.start >= 1.5 &&
                  !spans.any(
                    (o) =>
                        o.speaker != id &&
                        min(s.end, o.end) - max(s.start, o.start) > .05,
                  ),
            )
            .toList()
          ..sort((a, b) => (b.end - b.start).compareTo(a.end - a.start));
    if (candidates.isEmpty) {
      vectors[id] = null;
      continue;
    }
    final s = candidates.first,
        a = max(0, (s.start * 16000).ceil()),
        b = min(samples.length, (s.end * 16000).floor());
    final stream = extractor.createStream();
    try {
      stream.acceptWaveform(
        samples: Float32List.sublistView(samples, a, b),
        sampleRate: 16000,
      );
      stream.inputFinished();
      vectors[id] = extractor.isReady(stream)
          ? extractor.compute(stream).toList()
          : null;
    } finally {
      stream.free();
    }
  }
  return spans
      .map(
        (s) => LocalVoiceSpan(
          s.start,
          s.end,
          s.speaker,
          embedding: vectors[s.speaker],
        ),
      )
      .toList();
}
