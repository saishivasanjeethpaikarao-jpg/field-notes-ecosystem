import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:field_notes/cloud_audio_segments.dart';
import 'package:field_notes/cloud_speech_job.dart';

CloudSpeechJob make() => CloudSpeechJob.create(
  noteId: 'visit',
  consentVersion: 'gemini-unpaid-2026-11-13-v1',
  language: 'auto',
  sourceSha256: List.filled(64, 'a').join(),
  plan: [
    const AudioSegment(0, 0, 4800000),
    const AudioSegment(1, 4768000, 9600000 - 32000),
  ],
);
void main() {
  test('jobs pin provider language consent and unique keys', () {
    final j = make();
    final other = make();
    expect(j.segments.first.key, isNot(other.segments.first.key));
    final restored = CloudSpeechJob.fromJson(j.toJson());
    expect(restored.provider, 'gemini-3.5-transcribe');
    expect(restored.language, 'auto');
    expect(restored.consentVersion, 'gemini-unpaid-2026-11-13-v1');
  });
  test('restart turns sending into unknown, never ready to repeat', () {
    final j = make();
    j.markSending(j.nextReady!.key);
    final restored = CloudSpeechJob.fromJson(j.toJson());
    restored.recoverAfterRestart();
    expect(restored.segments.first.state, SegmentState.unknown);
    expect(restored.nextReady, isNull);
    restored.resumeUnsent();
    expect(restored.nextReady, isNull);
  });
  test('stored result resolves unknown without another inference', () {
    final j = make();
    final key = j.nextReady!.key;
    j.markSending(key);
    j.recoverAfterRestart();
    j.markComplete(key, 'మాటలు');
    expect(j.completedCount, 1);
    expect(j.nextReady!.key, j.segments.last.key);
    expect(j.segments.first.text, 'మాటలు');
  });
  test('quota pause and resume preserve finished text and all unsent tail', () {
    final j = make();
    final key = j.nextReady!.key;
    j.markSending(key);
    j.markComplete(key, 'words');
    j.pauseUnsent();
    expect(j.nextReady, isNull);
    expect(j.completed, isFalse);
    final restored = CloudSpeechJob.fromJson(j.toJson());
    restored.resumeUnsent();
    expect(restored.nextReady!.key, j.segments.last.key);
    expect(restored.completedCount, 1);
  });
  test('cancel cannot remove already-sent or completed source results', () {
    final j = make();
    final key = j.nextReady!.key;
    j.markSending(key);
    j.cancelUnsent();
    expect(j.segments.first.state, SegmentState.sending);
    expect(j.segments.last.state, SegmentState.canceled);
    expect(j.completed, isFalse);
  });
  test('empty success and repeated completed send refused', () {
    final j = make();
    final key = j.nextReady!.key;
    j.markSending(key);
    expect(() => j.markComplete(key, ' '), throwsStateError);
    j.markComplete(key, 'words');
    expect(() => j.markSending(key), throwsStateError);
  });
  test(
    'atomic store persists pinned run and does not hide corrupt file',
    () async {
      final d = Directory.systemTemp.createTempSync('speech_jobs');
      try {
        final file = File('${d.path}/jobs.json');
        final store = CloudSpeechJobStore(file);
        final j = make();
        await store.save([j]);
        expect(
          (await store.load()).single.segments.first.key,
          j.segments.first.key,
        );
        await file.writeAsString('{broken');
        await expectLater(store.load(), throwsFormatException);
      } finally {
        d.deleteSync(recursive: true);
      }
    },
  );
  test('provider mismatch and duplicate keys refused on load', () {
    final map = make().toJson();
    map['provider'] = 'other';
    expect(() => CloudSpeechJob.fromJson(map), throwsFormatException);
    final j = make().toJson();
    final a = j['segments'] as List;
    (a.last as Map)['key'] = (a.first as Map)['key'];
    expect(() => CloudSpeechJob.fromJson(j), throwsFormatException);
  });
}
