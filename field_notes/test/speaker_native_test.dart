import 'dart:io';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:field_notes/speaker_native.dart';

void main() {
  test(
    'actual native public multi-speaker recording, bounded global speaker pipeline',
    () async {
      final root = Directory('/tmp/speaker-eval');
      final checkpoints = await Directory.systemTemp.createTemp(
        'speaker-native-test',
      );
      addTearDown(() => checkpoints.delete(recursive: true));
      final out = await analyzeNativeSpeakers(
        path:
            '${root.path}/${Platform.environment['FIELD_NOTES_SPEAKER_REPEAT'] == '1' ? 'returning-voices-public.wav' : '0-four-speakers-zh.wav'}',
        segmentation:
            '${root.path}/sherpa-onnx-pyannote-segmentation-3-0/model.int8.onnx',
        embedding: '${root.path}/nemo_en_titanet_small.onnx',
        checkpoints: checkpoints,
        onProgress: (a, b) async => true,
      );
      expect(out, isNotEmpty);
      if (Platform.environment['FIELD_NOTES_SPEAKER_REPEAT'] == '1') {
        expect(
          out.where((s) => s.start > 60 && s.start < 68 && s.speaker == 1),
          isNotEmpty,
          reason: 'Returning public first voice must retain its global label across windows',
        );
      }
      expect(
        out.every(
          (s) =>
              s.start >= 0 &&
              s.end <=
                  (Platform.environment['FIELD_NOTES_SPEAKER_REPEAT'] == '1'
                      ? 116.861
                      : 56.861),
        ),
        isTrue,
      );
      print(
        'NATIVE SPEAKERS ${jsonEncode(out.map((s) => s.toJson()).toList())}',
      );
      await File('/tmp/speaker-eval/actual-dart-native-spans.json')
          .writeAsString(jsonEncode(out.map((s) => s.toJson()).toList()));
    },
    skip: Platform.environment['FIELD_NOTES_NATIVE_SPEAKERS'] != '1',
    timeout: const Timeout(Duration(minutes: 2)),
  );
}
