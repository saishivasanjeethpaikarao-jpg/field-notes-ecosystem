import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:field_notes/local_whisper.dart';
import 'package:field_notes/whisper_models.dart';

void main() {
  test('base fp32 decodes known sample 3x', () async {
    final provider = LocalWhisperProvider(
        manager: WhisperModelManager(baseDir: Directory('/tmp/whisper-base')),
        model: whisperBase);
    for (var i = 0; i < 3; i++) {
      final r = await provider.transcribe('/tmp/whisper-base/sherpa-onnx-whisper-base/test_wavs/0.wav');
      print('BASE DECODE $i: ${r.text}');
    }
  });
}