import 'dart:io';
import 'dart:typed_data';

/// Minimal WAV (PCM 16-bit) reader for on-device transcription.
/// sherpa-onnx wants 16 kHz mono float samples; recordings are written as
/// WAV by the record plugin, so no codec dependency is needed.
class WaveData {
  final Float32List samples;
  final int sampleRate;
  const WaveData(this.samples, this.sampleRate);
}

class WavFormatException implements Exception {
  final String message;
  WavFormatException(this.message);
  @override
  String toString() => 'WavFormatException: $message';
}

WaveData readWaveBytes(Uint8List bytes) {
  if (bytes.length < 44) throw WavFormatException('file too small');
  final bd = ByteData.sublistView(bytes);
  String tag(int off) => String.fromCharCodes(bytes.sublist(off, off + 4));
  if (tag(0) != 'RIFF' || tag(8) != 'WAVE') {
    throw WavFormatException('not a RIFF/WAVE file');
  }
  int off = 12;
  int? sampleRate, channels, bits;
  int dataOff = -1, dataLen = 0;
  int audioFormat = -1;
  while (off + 8 <= bytes.length) {
    final id = tag(off);
    final size = bd.getUint32(off + 4, Endian.little);
    final body = off + 8;
    if (body + size > bytes.length) break;
    if (id == 'fmt ') {
      audioFormat = bd.getUint16(body, Endian.little);
      channels = bd.getUint16(body + 2, Endian.little);
      sampleRate = bd.getUint32(body + 4, Endian.little);
      bits = bd.getUint16(body + 14, Endian.little);
    } else if (id == 'data') {
      dataOff = body;
      dataLen = size;
    }
    off = body + size + (size.isOdd ? 1 : 0);
  }
  if (audioFormat != 1) {
    throw WavFormatException('not PCM (format $audioFormat)');
  }
  if (bits != 16) throw WavFormatException('not 16-bit (got $bits)');
  if (channels == null || channels < 1) {
    throw WavFormatException('no channel info');
  }
  if (dataOff < 0) throw WavFormatException('no data chunk');
  final frames = dataLen ~/ (2 * channels);
  final out = Float32List(frames);
  for (var i = 0; i < frames; i++) {
    var acc = 0;
    for (var c = 0; c < channels; c++) {
      acc += bd.getInt16(dataOff + (i * channels + c) * 2, Endian.little);
    }
    out[i] = (acc / channels) / 32768.0;
  }
  return WaveData(out, sampleRate ?? 16000);
}

WaveData readWaveFile(String path) =>
    readWaveBytes(File(path).readAsBytesSync());
