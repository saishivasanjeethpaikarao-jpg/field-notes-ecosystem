import 'package:sherpa_onnx/sherpa_onnx.dart' as sherpa;

import 'transcription.dart';
import 'wav.dart';
import 'whisper_models.dart';

/// On-device Whisper transcription through sherpa-onnx. Audio never leaves
/// the phone; language is auto-detected (Telugu, Hindi, English and ~95
/// more are supported by whisper's multilingual models).
class LocalWhisperProvider implements TranscriptionProvider {
  LocalWhisperProvider({
    WhisperModelManager? manager,
    WhisperModel? model,
    this.language = 'auto',
  }) : manager = manager ?? WhisperModelManager(),
       model = model ?? whisperTiny;

  final WhisperModelManager manager;
  final WhisperModel model;
  final String language;

  @override
  String get id => '${model.id}-local';

  @override
  String get displayName => 'On-device ${model.displayName}';

  @override
  bool get isLocalOnly => true;

  @override
  String get languageSupport =>
      'Auto-detects the language per recording (Telugu, Hindi, English and ~95 more)';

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
    sherpa.OfflineRecognizer? recognizer;
    sherpa.OfflineStream? stream;
    try {
      final wave = readWaveFile(audioPath);
      sherpa.initBindings();
      final config = sherpa.OfflineRecognizerConfig(
        model: sherpa.OfflineModelConfig(
          whisper: sherpa.OfflineWhisperModelConfig(
            encoder: await manager.encoderPath(model),
            decoder: await manager.decoderPath(model),
            task: 'transcribe',
            language: language == 'auto' ? '' : language,
          ),
          tokens: await manager.tokensPath(model),
          modelType: 'whisper',
          numThreads: 1,
        ),
      );
      recognizer = sherpa.OfflineRecognizer(config);
      stream = recognizer.createStream();
      stream.acceptWaveform(samples: wave.samples, sampleRate: wave.sampleRate);
      recognizer.decode(stream);
      final text = recognizer.getResult(stream).text.trim();
      if (text.isEmpty) {
        return TranscriptResult(
          status: TranscriptionStatus.failed,
          providerId: id,
          error: 'No speech was recognized in this recording.',
        );
      }
      return TranscriptResult(
        status: TranscriptionStatus.done,
        providerId: id,
        text: text,
        engine: '${model.id}-sherpa-onnx',
        requestedLanguage: language,
      );
    } on WavFormatException catch (e) {
      return TranscriptResult(
        status: TranscriptionStatus.failed,
        providerId: id,
        error: 'Unreadable audio file: ${e.message}',
      );
    } catch (e) {
      return TranscriptResult(
        status: TranscriptionStatus.failed,
        providerId: id,
        error: 'Transcription failed: $e',
      );
    } finally {
      stream?.free();
      recognizer?.free();
    }
  }
}
