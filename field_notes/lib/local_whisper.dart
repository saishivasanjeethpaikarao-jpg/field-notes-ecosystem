import 'package:sherpa_onnx/sherpa_onnx.dart' as sherpa;

import 'transcription.dart';

import 'dart:io';
import 'dart:isolate';

import 'local_audio_job.dart';
import 'whisper_models.dart';

/// On-device Whisper transcription through sherpa-onnx. Audio never leaves
/// the phone; language is auto-detected (Telugu, Hindi, English and ~95
/// more are supported by whisper's multilingual models).
class LocalWhisperProvider implements TranscriptionProvider {
  LocalWhisperProvider({
    WhisperModelManager? manager,
    WhisperModel? model,
    this.language = 'auto',
    this.onProgress,
    this.accessStillAllowed,
  }) : manager = manager ?? WhisperModelManager(),
       model = model ?? whisperTiny;

  final WhisperModelManager manager;
  final WhisperModel model;
  final String language;
  final void Function(String message)? onProgress;
  final bool Function()? accessStillAllowed;
  static final Set<String> _active = {};

  @override
  String get id => '${model.id}-local';

  @override
  String get displayName => 'On-device ${model.displayName}';

  @override
  bool get isLocalOnly => true;

  @override
  String get languageSupport =>
      'Auto-detects language per short part. Long-recording phone speed and accuracy need checking.';

  @override
  Future<TranscriptResult> transcribe(String audioPath) async {
    if (!await manager.isInstalled(model)) {
      return TranscriptResult(
        status: TranscriptionStatus.failed,
        providerId: id,
        error: 'Model not downloaded yet. Download it from Settings first.',
      );
    }
    if (!audioPath.toLowerCase().endsWith('.wav')) {
      return TranscriptResult(
        status: TranscriptionStatus.failed,
        providerId: id,
        error: 'Only WAV recordings can be transcribed on-device. New recordings use WAV; older m4a notes can be shared out instead.',
      );
    }
    if (!await File(audioPath).exists())
      return TranscriptResult(
        status: TranscriptionStatus.failed,
        providerId: id,
        error: 'Original recording is missing. Local progress cannot resume without it.',
      );
    final lock = '$audioPath:${model.id}:$language';
    if (!_active.add(lock))
      return TranscriptResult(
        status: TranscriptionStatus.failed,
        providerId: id,
        error: 'This recording is already being transcribed on-device.',
      );
    final progress = ReceivePort();
    progress.listen((event) {
      if (event is List && event.length == 3) {
        final allowed = accessStillAllowed?.call() ?? true;
        if (allowed)
          onProgress?.call(
            'On-device: ${event[0]} of ${event[1]} parts saved. Keep the app open; retry resumes if interrupted.',
          );
        (event[2] as SendPort).send(allowed);
      }
    });
    try {
      final encoder = await manager.encoderPath(model);
      final decoder = await manager.decoderPath(model);
      final tokens = await manager.tokensPath(model);
      final checkpointRoot =
          '${(await manager.modelDir(model)).parent.path}/local-transcription-progress';
      final selectedLanguage = language;
      final key = '${model.id}:fp32:$selectedLanguage';
      final config = <String, String>{
        'encoder': encoder,
        'decoder': decoder,
        'tokens': tokens,
        'language': selectedLanguage,
        'key': key,
        'path': audioPath,
        'checkpoints': checkpointRoot,
      };
      final port = progress.sendPort;
      final text = await Isolate.run(() => _runLocalModel(config, port));
      return TranscriptResult(
        status: TranscriptionStatus.done,
        providerId: id,
        text: text,
        engine: '${model.id}-sherpa-onnx-local25',
        requestedLanguage: language,
      );
    } catch (e) {
      return TranscriptResult(
        status: TranscriptionStatus.failed,
        providerId: id,
        error: '$e',
      );
    } finally {
      progress.close();
      _active.remove(lock);
    }
  }
}

Future<String> _runLocalModel(
  Map<String, String> config,
  SendPort progress,
) async {
  sherpa.initBindings();
  final language = config['language']!;
  final recognizer = sherpa.OfflineRecognizer(
    sherpa.OfflineRecognizerConfig(
      model: sherpa.OfflineModelConfig(
        whisper: sherpa.OfflineWhisperModelConfig(
          encoder: config['encoder']!,
          decoder: config['decoder']!,
          task: 'transcribe',
          language: language == 'auto' ? '' : language,
        ),
        tokens: config['tokens']!,
        modelType: 'whisper',
        numThreads: 1,
      ),
    ),
  );
  try {
    return await decodeLocalRecording(
      path: config['path']!,
      checkpoints: Directory(config['checkpoints']!),
      modelKey: config['key']!,
      onProgress: (done, total) async {
        final permission = ReceivePort();
        progress.send([done, total, permission.sendPort]);
        try {
          if (await permission.first != true) {
            await discardLocalProgress(
              config['path']!,
              Directory(config['checkpoints']!),
            );
            throw StateError(
              'Local transcription stopped. Note changed or was deleted.',
            );
          }
        } finally {
          permission.close();
        }
      },
      decode: (samples) async {
        final stream = recognizer.createStream();
        try {
          stream.acceptWaveform(samples: samples, sampleRate: 16000);
          recognizer.decode(stream);
          return recognizer.getResult(stream).text;
        } finally {
          stream.free();
        }
      },
    );
  } finally {
    recognizer.free();
  }
}
