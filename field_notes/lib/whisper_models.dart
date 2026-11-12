import 'dart:io';

import 'package:archive/archive.dart';
import 'package:path_provider/path_provider.dart';

/// On-device Whisper model catalog and downloads.
///
/// Models come from the sherpa-onnx project's public GitHub releases - no
/// account, no key, no quota. Downloads are large and happen on the user's
/// own phone, so the UI must say the size and warn to use Wi-Fi.
class WhisperModel {
  final String id;
  final String displayName;
  final String url;
  final int downloadBytes;
  final String dirName;
  final String encoderFile;
  final String decoderFile;
  final String tokensFile;
  final String qualityNote;

  const WhisperModel({
    required this.id,
    required this.displayName,
    required this.url,
    required this.downloadBytes,
    required this.dirName,
    this.encoderFile = 'encoder.int8.onnx',
    this.decoderFile = 'decoder.int8.onnx',
    this.tokensFile = 'tokens.txt',
    required this.qualityNote,
  });
}

// File names verified against the actual release archives (11 Nov 2026):
// each file carries the model-name prefix, e.g. tiny-encoder.onnx.
// We extract the fp32 files, not the int8 ones: on 11 Nov 2026 the int8
// decoder produced unstable output (correct, truncated and garbage text for
// the same audio across identical runs, x64 Linux) while fp32 was stable
// 5/5. Stability beats the ~50 MB saving for a notes app.
const whisperTiny = WhisperModel(
  id: 'whisper-tiny',
  displayName: 'Whisper tiny (111 MB)',
  url: 'https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/sherpa-onnx-whisper-tiny.tar.bz2',
  downloadBytes: 116204861,
  dirName: 'sherpa-onnx-whisper-tiny',
  encoderFile: 'tiny-encoder.onnx',
  decoderFile: 'tiny-decoder.onnx',
  tokensFile: 'tiny-tokens.txt',
  qualityNote: 'Fastest, roughest. Fine for clear speech; may stumble on names. 111 MB to download, about 150 MB once installed.',
);

const whisperBase = WhisperModel(
  id: 'whisper-base',
  displayName: 'Whisper base (198 MB)',
  url: 'https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/sherpa-onnx-whisper-base.tar.bz2',
  downloadBytes: 207557382,
  dirName: 'sherpa-onnx-whisper-base',
  encoderFile: 'base-encoder.onnx',
  decoderFile: 'base-decoder.onnx',
  tokensFile: 'base-tokens.txt',
  qualityNote: 'Bigger and slower. Try this if tiny makes too many mistakes. 198 MB to download, about 290 MB once installed.',
);

const whisperModelCatalog = [whisperTiny, whisperBase];

class WhisperModelManager {
  WhisperModelManager({Directory? baseDir}) : _baseDir = baseDir;

  final Directory? _baseDir;

  Future<Directory> _root() async =>
      _baseDir ?? await getApplicationDocumentsDirectory();

  Future<Directory> modelDir(WhisperModel m) async =>
      Directory('${(await _root()).path}/${m.dirName}');

  Future<String> encoderPath(WhisperModel m) async =>
      '${(await modelDir(m)).path}/${m.encoderFile}';
  Future<String> decoderPath(WhisperModel m) async =>
      '${(await modelDir(m)).path}/${m.decoderFile}';
  Future<String> tokensPath(WhisperModel m) async =>
      '${(await modelDir(m)).path}/${m.tokensFile}';

  Future<bool> isInstalled(WhisperModel m) async {
    final dir = await modelDir(m);
    for (final f in [m.encoderFile, m.decoderFile, m.tokensFile]) {
      final file = File('${dir.path}/$f');
      if (!file.existsSync() || file.lengthSync() == 0) return false;
    }
    return true;
  }

  /// Downloads and extracts a model. Only the fp32 encoder/decoder and
  /// tokens named on the model are kept; the rest of the archive is
  /// skipped. [onProgress] gets 0..1 during the download.
  Future<void> download(
    WhisperModel m, {
    void Function(double progress)? onProgress,
  }) async {
    final root = await _root();
    final tarPath = '${root.path}/${m.dirName}.tar.bz2';
    final tarFile = File(tarPath);

    final client = HttpClient();
    try {
      final req = await client.getUrl(Uri.parse(m.url));
      final resp = await req.close();
      if (resp.statusCode != 200) {
        throw HttpException('download failed with HTTP ${resp.statusCode}');
      }
      final sink = tarFile.openWrite();
      var received = 0;
      final total = resp.contentLength > 0
          ? resp.contentLength
          : m.downloadBytes;
      await for (final chunk in resp) {
        sink.add(chunk);
        received += chunk.length;
        onProgress?.call((received / total).clamp(0.0, 1.0));
      }
      await sink.close();
    } finally {
      client.close();
    }

    try {
      await extractModelArchive(m, tarFile);
    } finally {
      if (tarFile.existsSync()) tarFile.deleteSync();
    }
  }

  Future<void> delete(WhisperModel m) async {
    final dir = await modelDir(m);
    if (dir.existsSync()) await dir.delete(recursive: true);
  }
}

/// Extracts only the files the recognizer needs from a whisper tar.bz2.
/// Exposed for tests.
Future<void> extractModelArchive(
  WhisperModel m,
  File tarFile, {
  Directory? baseDir,
}) async {
  final compressed = await tarFile.readAsBytes();
  final tarBytes = BZip2Decoder().decodeBytes(compressed);
  final archive = TarDecoder().decodeBytes(tarBytes);
  final root = baseDir ?? await getApplicationDocumentsDirectory();
  final outDir = Directory('${root.path}/${m.dirName}');
  await outDir.create(recursive: true);
  final wanted = {m.encoderFile, m.decoderFile, m.tokensFile};
  var found = 0;
  for (final entry in archive.files) {
    final name = entry.name.split('/').last;
    if (!wanted.contains(name) || !entry.isFile) continue;
    final out = File('${outDir.path}/$name');
    await out.writeAsBytes(entry.content as List<int>);
    found++;
  }
  if (found < wanted.length) {
    await outDir.delete(recursive: true);
    throw const FormatException('archive is missing model files');
  }
}
