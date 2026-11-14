import 'dart:io';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

class SpeakerModels {
  SpeakerModels({Directory? directory, http.Client Function()? clientFactory})
    : _directory = directory,
      _clientFactory = clientFactory;
  final http.Client Function()? _clientFactory;
  static Future<void>? _downloading;
  final Directory? _directory;
  Future<Directory> get root async => Directory(
    '${(_directory ?? await getApplicationDocumentsDirectory()).path}/speaker-models-v1',
  );
  static const segmentationSha =
      'd582f4b4c6b48205de7e0643c57df0df5615a3c176189be3fc461e9d18827b5d';
  static const embeddingSha =
      'ad4a1802485d8b34c722d2a9d04249662f2ece5d28a7a039063ca22f515a789e';
  Future<(String, String)> paths() async {
    final r = await root;
    return ('${r.path}/segmentation.int8.onnx', '${r.path}/titanet-small.onnx');
  }

  Future<bool> ready() async {
    final (a, b) = await paths();
    for (final p in [a, b]) {
      if (!await File(p).exists()) return false;
    }
    return true;
  }

  Future<void> verify() async {
    final (a, b) = await paths();
    for (final item in [(a, segmentationSha), (b, embeddingSha)]) {
      if ((await sha256.bind(File(item.$1).openRead()).first).toString() !=
          item.$2)
        throw StateError(
          'Speaker model integrity check failed. Download again.',
        );
    }
  }

  Future<void> download(void Function(int received, int total) progress) async {
    if (_downloading != null) {
      await _downloading;
      return;
    }
    final pending = _performDownload(progress);
    _downloading = pending;
    try {
      await pending;
    } finally {
      _downloading = null;
    }
  }

  Future<void> _performDownload(
    void Function(int received, int total) progress,
  ) async {
    final r = await root;
    await r.create(recursive: true);
    final (a, b) = await paths();
    final client = _clientFactory?.call() ?? http.Client();
    Future<File> fetch(String url, String name, int maxBytes) async {
      final f = File('${r.path}/$name.part'), sink = f.openWrite();
      try {
        final response = await client.send(http.Request('GET', Uri.parse(url)));
        if (response.statusCode != 200)
          throw StateError('Model download unavailable. Try again later.');
        var count = 0;
        await for (final bytes in response.stream) {
          count += bytes.length;
          if (count > maxBytes) throw StateError('Unexpected model size.');
          sink.add(bytes);
          progress(count, response.contentLength ?? maxBytes);
        }
        await sink.flush();
      } finally {
        await sink.close();
      }
      return f;
    }

    try {
      final archiveFile = await fetch(
        'https://github.com/k2-fsa/sherpa-onnx/releases/download/speaker-segmentation-models/sherpa-onnx-pyannote-segmentation-3-0.tar.bz2',
        'segmentation',
        8 * 1024 * 1024,
      );
      if ((await sha256.bind(archiveFile.openRead()).first).toString() !=
          '24615ee884c897d9d2ba09bb4d30da6bb1b15e685065962db5b02e76e4996488')
        throw StateError('Download integrity check failed.');
      final archive = TarDecoder().decodeBytes(
        BZip2Decoder().decodeBytes(await archiveFile.readAsBytes()),
      );
      final model = archive.files
          .where(
            (f) =>
                f.name ==
                'sherpa-onnx-pyannote-segmentation-3-0/model.int8.onnx',
          )
          .single;
      if (model.size > 2 * 1024 * 1024)
        throw StateError('Unexpected speaker model.');
      final tmp = File('$a.part');
      await tmp.writeAsBytes(model.content as List<int>, flush: true);
      if ((await sha256.bind(tmp.openRead()).first).toString() !=
          segmentationSha)
        throw StateError('Model integrity check failed.');
      final embed = await fetch(
        'https://github.com/k2-fsa/sherpa-onnx/releases/download/speaker-recongition-models/nemo_en_titanet_small.onnx',
        'embedding',
        42 * 1024 * 1024,
      );
      if ((await sha256.bind(embed.openRead()).first).toString() !=
          embeddingSha)
        throw StateError('Model integrity check failed.');
      await tmp.rename(a);
      await embed.rename(b);
      await archiveFile.delete();
    } finally {
      client.close();
      await for (final f in r.list()) {
        if (f is File && f.path.endsWith('.part')) await f.delete();
      }
    }
  }
}
