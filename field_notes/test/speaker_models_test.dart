import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:field_notes/speaker_models.dart';

void main() {
  test('failed or corrupt download is rejected with no usable model or partial residue', () async {
    for (final status in [503, 200]) {
      final d = await Directory.systemTemp.createTemp('speaker-integrity');
      try {
        final m = SpeakerModels(
          directory: d,
          clientFactory: () =>
              MockClient((_) async => http.Response('untrusted model', status)),
        );
        await expectLater(m.download((_, __) {}), throwsStateError);
        expect(await m.ready(), false);
        expect((await (await m.root).list().toList()), isEmpty);
      } finally {
        await d.delete(recursive: true);
      }
    }
  });
  test('corrupt saved models never pass verification', () async {
    final d = await Directory.systemTemp.createTemp('speaker-integrity');
    try {
      final m = SpeakerModels(directory: d);
      final (a, b) = await m.paths();
      await File(a).parent.create(recursive: true);
      await File(a).writeAsString('tampered');
      await File(b).writeAsString('tampered');
      expect(await m.ready(), true);
      await expectLater(m.verify(), throwsStateError);
    } finally {
      await d.delete(recursive: true);
    }
  });
}
