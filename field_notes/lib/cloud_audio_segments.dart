// Read-only segmentation of the app's PCM16/16kHz/mono WAV recordings.
// A segment length is a transfer size, never a recording-length cutoff.
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

class AudioSegment {
  const AudioSegment(this.index, this.startFrame, this.endFrame);
  final int index;
  final int startFrame;
  final int endFrame;
  double get startSeconds => startFrame / 16000;
  double get endSeconds => endFrame / 16000;
  int get frameCount => endFrame - startFrame;
}

class CloudWavePlan {
  CloudWavePlan._(this.path, this.dataOffset, this.frames);
  final String path;
  final int dataOffset;
  final int frames;
  double get durationSeconds => frames / 16000;

  static Future<CloudWavePlan> open(String path) async {
    final f = await File(path).open(mode: FileMode.read);
    try {
      final length = await f.length();
      Future<Uint8List> read(int n) async {
        final b = await f.read(n);
        if (b.length != n) throw const FormatException('Incomplete WAV file.');
        return b;
      }

      final head = await read(12);
      String tag(Uint8List b, int o) =>
          String.fromCharCodes(b.sublist(o, o + 4));
      if (tag(head, 0) != 'RIFF' || tag(head, 8) != 'WAVE') {
        throw const FormatException(
          'This recording needs WAV conversion before cloud segmentation.',
        );
      }
      final riffEnd =
          ByteData.sublistView(head).getUint32(4, Endian.little) + 8;
      if (riffEnd > length || riffEnd < 44)
        throw const FormatException('Incomplete WAV file.');
      int? offset, count;
      var validFormat = false;
      while (await f.position() + 8 <= riffEnd) {
        final chunk = await read(8);
        final size = ByteData.sublistView(chunk).getUint32(4, Endian.little);
        final body = await f.position();
        if (body + size > riffEnd)
          throw const FormatException('Incomplete WAV chunk.');
        if (tag(chunk, 0) == 'fmt ') {
          if (size < 16) throw const FormatException('Invalid WAV format.');
          final fmt = ByteData.sublistView(await read(16));
          validFormat =
              fmt.getUint16(0, Endian.little) == 1 &&
              fmt.getUint16(2, Endian.little) == 1 &&
              fmt.getUint32(4, Endian.little) == 16000 &&
              fmt.getUint32(8, Endian.little) == 32000 &&
              fmt.getUint16(12, Endian.little) == 2 &&
              fmt.getUint16(14, Endian.little) == 16;
        } else if (tag(chunk, 0) == 'data') {
          if (offset != null || size.isOdd || size == 0)
            throw const FormatException('Invalid WAV audio data.');
          offset = body;
          count = size ~/ 2;
        }
        await f.setPosition(body + size + (size.isOdd ? 1 : 0));
      }
      if (!validFormat || offset == null || count == null) {
        throw const FormatException(
          'Cloud segmentation requires PCM16 mono WAV at 16 kHz. Original audio was not changed.',
        );
      }
      return CloudWavePlan._(path, offset, count);
    } finally {
      await f.close();
    }
  }

  List<AudioSegment> segments() {
    const window = 300 * 16000;
    const overlap = 2 * 16000;
    final result = <AudioSegment>[];
    var start = 0;
    while (start < frames) {
      final end = min(frames, start + window);
      result.add(AudioSegment(result.length, start, end));
      if (end == frames) break;
      start = end - overlap;
    }
    return result;
  }

  Future<Uint8List> readSegment(AudioSegment segment) async {
    // Only segments from this plan can cause reads; no unbounded file load.
    final plans = segments();
    if (segment.index < 0 ||
        segment.index >= plans.length ||
        plans[segment.index].startFrame != segment.startFrame ||
        plans[segment.index].endFrame != segment.endFrame) {
      throw const FormatException('Invalid audio segment.');
    }
    final f = await File(path).open(mode: FileMode.read);
    try {
      await f.setPosition(dataOffset + segment.startFrame * 2);
      final audio = await f.read(segment.frameCount * 2);
      if (audio.length != segment.frameCount * 2)
        throw const FormatException(
          'Original recording changed or is incomplete.',
        );
      final out = Uint8List(44 + audio.length);
      final b = ByteData.sublistView(out);
      void tag(int o, String s) => out.setRange(o, o + s.length, s.codeUnits);
      tag(0, 'RIFF');
      b.setUint32(4, 36 + audio.length, Endian.little);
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
      b.setUint32(40, audio.length, Endian.little);
      out.setRange(44, out.length, audio);
      return out;
    } finally {
      await f.close();
    }
  }
}
