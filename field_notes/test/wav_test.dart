import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:field_notes/wav.dart';
import 'package:field_notes/whisper_models.dart';

Uint8List makeWav(
    {int sampleRate = 16000,
    int channels = 1,
    required List<int> samples}) {
  final dataLen = samples.length * 2;
  final out = BytesBuilder();
  void str(String s) => out.add(s.codeUnits);
  void u32(int v) =>
      out.add(Uint8List(4)..buffer.asByteData().setUint32(0, v, Endian.little));
  void u16(int v) =>
      out.add(Uint8List(2)..buffer.asByteData().setUint16(0, v, Endian.little));
  str('RIFF');
  u32(36 + dataLen);
  str('WAVE');
  str('fmt ');
  u32(16);
  u16(1); // PCM
  u16(channels);
  u32(sampleRate);
  u32(sampleRate * channels * 2); // byte rate
  u16(channels * 2); // block align
  u16(16); // bits
  str('data');
  u32(dataLen);
  for (final s in samples) {
    final b = Uint8List(2)..buffer.asByteData().setInt16(0, s, Endian.little);
    out.add(b);
  }
  return out.toBytes();
}

void main() {
  group('readWaveBytes', () {
    test('reads mono PCM16 samples and sample rate', () {
      final wav = makeWav(samples: [0, 16384, -16384, 32767, -32768]);
      final wave = readWaveBytes(wav);
      expect(wave.sampleRate, 16000);
      expect(wave.samples.length, 5);
      expect(wave.samples[0], 0.0);
      expect(wave.samples[1], closeTo(0.5, 0.001));
      expect(wave.samples[2], closeTo(-0.5, 0.001));
      expect(wave.samples[4], closeTo(-1.0, 0.001));
    });

    test('downmixes stereo to mono', () {
      // left 16384, right -16384 -> average 0
      final wav = makeWav(channels: 2, samples: [16384, -16384, 8192, 8192]);
      final wave = readWaveBytes(wav);
      expect(wave.samples.length, 2);
      expect(wave.samples[0], closeTo(0.0, 0.001));
      expect(wave.samples[1], closeTo(0.25, 0.001));
    });

    test('rejects non-WAV and truncated files', () {
      expect(() => readWaveBytes(Uint8List(10)),
          throwsA(isA<WavFormatException>()));
      final notWav = Uint8List(64);
      expect(() => readWaveBytes(notWav),
          throwsA(isA<WavFormatException>()));
    });
  });

  group('extractModelArchive', () {
    test('extracts only the needed files and reports installed', () async {
      final dir = Directory.systemTemp.createTempSync('fn_model');
      addTearDown(() => dir.deleteSync(recursive: true));
      // Build a tiny tar.bz2 mimicking the release layout: files live under
      // sherpa-onnx-whisper-tiny/ next to fp32 variants we skip.
      final archive = Archive();
      for (final name in [
        'tiny-encoder.onnx',
        'tiny-decoder.onnx',
        'tiny-tokens.txt'
      ]) {
        archive.addFile(ArchiveFile(
            'sherpa-onnx-whisper-tiny/$name', 4, Uint8List.fromList([1, 2, 3, 4])));
      }
      archive.addFile(ArchiveFile(
          'sherpa-onnx-whisper-tiny/tiny-encoder.int8.onnx',
          4,
          Uint8List.fromList([9, 9, 9, 9]))); // int8, must be skipped (unstable)
      final tarBytes = TarEncoder().encode(archive);
      final bz2 = BZip2Encoder().encode(tarBytes);
      final tarFile = File('${dir.path}/model.tar.bz2')
        ..writeAsBytesSync(bz2);

      await extractModelArchive(whisperTiny, tarFile, baseDir: dir);

      final outDir = Directory('${dir.path}/sherpa-onnx-whisper-tiny');
      expect(File('${outDir.path}/tiny-encoder.onnx').existsSync(), isTrue);
      expect(File('${outDir.path}/tiny-decoder.onnx').existsSync(), isTrue);
      expect(File('${outDir.path}/tiny-tokens.txt').existsSync(), isTrue);
      expect(File('${outDir.path}/tiny-encoder.int8.onnx').existsSync(), isFalse);
      expect(await WhisperModelManager(baseDir: dir).isInstalled(whisperTiny),
          isTrue);
    });

    test('throws and cleans up when model files are missing', () async {
      final dir = Directory.systemTemp.createTempSync('fn_model2');
      addTearDown(() => dir.deleteSync(recursive: true));
      final archive = Archive()
        ..addFile(ArchiveFile('sherpa-onnx-whisper-tiny/tiny-tokens.txt', 4,
            Uint8List.fromList([1, 2, 3, 4])));
      final tarFile = File('${dir.path}/model.tar.bz2')
        ..writeAsBytesSync(BZip2Encoder().encode(TarEncoder().encode(archive)));
      expect(
          () => extractModelArchive(whisperTiny, tarFile, baseDir: dir),
          throwsA(isA<FormatException>()));
      expect(Directory('${dir.path}/sherpa-onnx-whisper-tiny').existsSync(),
          isFalse);
    });
  });

  group('WhisperModelManager', () {
    test('isInstalled false for empty and partial model dirs', () async {
      final dir = Directory.systemTemp.createTempSync('fn_model3');
      addTearDown(() => dir.deleteSync(recursive: true));
      final mgr = WhisperModelManager(baseDir: dir);
      expect(await mgr.isInstalled(whisperTiny), isFalse);
      final mdir = Directory('${dir.path}/sherpa-onnx-whisper-tiny')
        ..createSync();
      File('${mdir.path}/tiny-tokens.txt').writeAsBytesSync([1]);
      expect(await mgr.isInstalled(whisperTiny), isFalse);
    });
  });
}
