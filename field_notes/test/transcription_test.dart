import 'package:flutter_test/flutter_test.dart';
import 'package:field_notes/transcription.dart';

void main() {
  group('NoTranscriptionProvider (default)', () {
    test('is local-only and reports notAvailable without touching audio',
        () async {
      const p = NoTranscriptionProvider();
      expect(p.isLocalOnly, isTrue);
      final r = await p.transcribe('/nonexistent/file.m4a');
      expect(r.status, TranscriptionStatus.notAvailable);
      expect(r.text, isEmpty);
      expect(r.providerId, 'none');
    });
  });

  group('TranscriptionService', () {
    test('defaults to the no-transcription provider', () async {
      final s = TranscriptionService();
      expect(s.provider.id, 'none');
      final r = await s.transcribeNote('/tmp/a.m4a');
      expect(r.status, TranscriptionStatus.notAvailable);
    });

    test('passes through to the configured provider', () async {
      final s = TranscriptionService(provider: _FakeProvider());
      final r = await s.transcribeNote('/tmp/a.m4a');
      expect(r.status, TranscriptionStatus.done);
      expect(r.text, 'fake transcript');
      expect(r.providerId, 'fake');
    });
  });

  group('TranscriptResult json', () {
    test('round-trips done and failed results', () {
      const done = TranscriptResult(
          status: TranscriptionStatus.done, providerId: 'fake', text: 'hi');
      final back = TranscriptResult.fromJson(done.toJson());
      expect(back.status, TranscriptionStatus.done);
      expect(back.text, 'hi');

      const failed = TranscriptResult(
          status: TranscriptionStatus.failed,
          providerId: 'fake',
          error: 'boom');
      final backF = TranscriptResult.fromJson(failed.toJson());
      expect(backF.status, TranscriptionStatus.failed);
      expect(backF.error, 'boom');
    });

    test('unknown stored status degrades to notAvailable', () {
      final r = TranscriptResult.fromJson({'status': 'weird'});
      expect(r.status, TranscriptionStatus.notAvailable);
    });
  });
}

class _FakeProvider implements TranscriptionProvider {
  @override
  String get id => 'fake';
  @override
  String get displayName => 'Fake';
  @override
  bool get isLocalOnly => true;
  @override
  String get languageSupport => 'auto';
  @override
  Future<TranscriptResult> transcribe(String audioPath) async =>
      const TranscriptResult(
          status: TranscriptionStatus.done,
          providerId: 'fake',
          text: 'fake transcript');
}
