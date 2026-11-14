import 'package:flutter_test/flutter_test.dart';
import 'package:field_notes/dragonfly_transcription.dart';
import 'package:field_notes/transcription.dart';

void main() {
  test('inactive Dragonfly never reads even a nonexistent recording', () async {
    const p = DragonflyTranscriptionProvider();
    final r = await p.transcribe('/does-not-exist/personal.wav');
    expect(p.id, 'dragonfly');
    expect(p.isLocalOnly, false);
    expect(r.status, TranscriptionStatus.failed);
    expect(r.providerId, 'dragonfly');
    expect(r.error, contains('uploads are not enabled'));
    expect(r.text, isEmpty);
    expect(r.summary, isEmpty);
  });
}
