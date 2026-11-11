import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sherpa_onnx/sherpa_onnx.dart' as sherpa;
import 'package:field_notes/local_whisper.dart';
import 'package:field_notes/transcription.dart';
import 'package:field_notes/whisper_models.dart';

/// Real on-device inference against the public sherpa-onnx whisper tiny
/// model and its bundled known-transcript English samples. Runs on the dev
/// box (Linux x64 native libs from the sherpa_onnx_linux package); skipped
/// automatically when the model or native libs are absent.
void main() {
  final libDir = Directory(
      '${Platform.environment['HOME']}/.pub-cache/hosted/pub.dev/sherpa_onnx_linux-2.0.1/linux/x64');
  final modelRoot = Directory('/tmp/whisper-tiny');
  final wav = File('/tmp/whisper-tiny/sherpa-onnx-whisper-tiny/test_wavs/0.wav');
  final canRun = libDir.existsSync() &&
      File('${libDir.path}/libsherpa-onnx-c-api.so').existsSync() &&
      wav.existsSync();

  test('whisper tiny transcribes known public English sample', () async {
    sherpa.initBindings(libDir.path);
    final provider = LocalWhisperProvider(
        manager: WhisperModelManager(baseDir: modelRoot));
    final result = await provider.transcribe(wav.path);
    // Reference transcript (from the model's own trans.txt):
    // "AFTER EARLY NIGHTFALL THE YELLOW LAMPS WOULD LIGHT UP HERE AND
    //  THERE THE SQUALID QUARTER OF THE BROTHELS"
    expect(result.status, TranscriptionStatus.done,
        reason: result.error ?? '');
    final upper = result.text.toUpperCase();
    expect(upper, contains('AFTER EARLY NIGHTFALL'));
    expect(upper, contains('YELLOW LAMPS'));
  }, skip: canRun ? false : 'model or linux native libs not present');

  test('provider reports a clean error for missing model', () async {
    final provider = LocalWhisperProvider(
        manager: WhisperModelManager(
            baseDir: Directory.systemTemp.createTempSync('fn_noml')));
    final result = await provider.transcribe(wav.path);
    expect(result.status, TranscriptionStatus.failed);
    expect(result.error, contains('Model not downloaded'));
  });

  test('provider refuses non-WAV audio honestly', () async {
    final provider = LocalWhisperProvider(
        manager: WhisperModelManager(baseDir: modelRoot));
    final result = await provider.transcribe('/tmp/old-note.m4a');
    expect(result.status, TranscriptionStatus.failed);
    expect(result.error, contains('Only WAV'));
  }, skip: canRun ? false : 'model not present');
}
