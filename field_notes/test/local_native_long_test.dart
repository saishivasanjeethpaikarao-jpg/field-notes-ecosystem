// Optional real native test using only public model-bundled sample WAVs.
// FIELD_NOTES_LOCAL_MODELS points to the parent of sherpa-onnx-whisper-tiny;
// LD_LIBRARY_PATH supplies that platform's sherpa2.0.1 native libraries.
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:field_notes/local_whisper.dart';
import 'package:field_notes/whisper_models.dart';
import 'package:field_notes/transcription.dart';

void main() {
  test(
    'real native decoding includes public sample speech after50seconds',
    () async {
      final root = Platform.environment['FIELD_NOTES_LOCAL_MODELS']!;
      final temp = await Directory.systemTemp.createTemp('local-native-long-');
      try {
        final bytes = Uint8List(44 + 75 * 32000);
        final b = ByteData.sublistView(bytes);
        void tag(int i, String s) =>
            bytes.setRange(i, i + s.length, s.codeUnits);
        tag(0, 'RIFF');
        b.setUint32(4, bytes.length - 8, Endian.little);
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
        b.setUint32(40, bytes.length - 44, Endian.little);
        // The public fixture WAVs carry canonical44bytePCM headers.
        for (final pair in [
          [0, 0],
          [25, 1],
          [50, 0],
        ]) {
          final sample = await File(
            '$root/sherpa-onnx-whisper-tiny/test_wavs/${pair[1]}.wav',
          ).readAsBytes();
          expect(String.fromCharCodes(sample.sublist(36, 40)), 'data');
          bytes.setRange(
            44 + pair[0] * 32000,
            44 + pair[0] * 32000 + sample.length - 44,
            sample.sublist(44),
          );
        }
        final wav = File('${temp.path}/public75.wav');
        await wav.writeAsBytes(bytes);
        final progress = <String>[];
        final result = await LocalWhisperProvider(
          manager: WhisperModelManager(baseDir: Directory(root)),
          language: 'en',
          onProgress: progress.add,
        ).transcribe(wav.path);
        expect(result.status, TranscriptionStatus.done, reason: result.error);
        expect(result.text.toUpperCase(), contains('GOD'));
        expect(result.text.toUpperCase().split('YELLOW LAMPS').length, 3);
        expect(progress.last, contains('3 of 3'));
      } finally {
        await temp.delete(recursive: true);
      }
    },
    timeout: const Timeout(Duration(minutes: 3)),
    skip: Platform.environment['FIELD_NOTES_LOCAL_MODELS'] == null
        ? 'requires public sample model fixture and native libs'
        : false,
  );
}
