import 'package:flutter_test/flutter_test.dart';
import 'package:field_notes/note.dart';
import 'package:field_notes/main.dart';

import 'dart:io';

void main() {
  test(
    'speech language setting survives save without clobbering other settings',
    () async {
      final dir = Directory.systemTemp.createTempSync('fn_language_');
      try {
        final store = SettingsStore(dir: dir);
        await store.save({'providerId': 'cloud', 'consent': 'yes'});
        await store.save({'speechLanguage': 'te'});
        final loaded = await SettingsStore(dir: dir).load();
        expect(loaded['speechLanguage'], 'te');
        expect(loaded['providerId'], 'cloud');
        expect(loaded['consent'], 'yes');
        await store.save({'speechLanguage': 'auto'});
        expect((await store.load())['speechLanguage'], 'auto');
      } finally {
        dir.deleteSync(recursive: true);
      }
    },
  );

  test('new speech run identity and language survive note persistence', () {
    final n = Note(
      id: 'jobs',
      createdAt: DateTime(2026),
      type: 'Field Visit',
      audioPath: '/source',
    );
    n.startSpeechRequest('te');
    final first = n.speechRequestId;
    final restored = Note.fromJson(n.toJson());
    expect(restored.speechRequestId, first);
    expect(restored.speechRequestLanguage, 'te');
    restored.startSpeechRequest('auto');
    expect(restored.speechRequestId, isNot(first));
    expect(restored.audioPath, '/source');
    expect(restored.speechRequestId.length, lessThanOrEqualTo(80));
    expect(
      RegExp(r'^[A-Za-z0-9_-]+$').hasMatch(restored.speechRequestId),
      isTrue,
    );
  });

  test(
    'new transcript archives unsafe draft, never applies generated replacement',
    () {
      final n = Note(
        id: 'incident',
        createdAt: DateTime(2026),
        type: 'Field Visit',
        audioPath: '/original.wav',
        transcript: 'old Tamil text',
        summary: 'Canal, March 2023, 200 litres',
        reviewed: true,
      );
      n.applySpeechResult(
        text: 'కొత్త మాటలు',
        engine: 'whisper-large-v3-turbo',
        provider: 'cloud',
        speakers: false,
      );
      expect(n.summary, '');
      expect(n.previousGeneratedSummaries, ['Canal, March 2023, 200 litres']);
      expect(n.transcript, 'కొత్త మాటలు');
      expect(n.originalTranscript, 'కొత్త మాటలు');
      expect(n.audioPath, '/original.wav');
      expect(n.reviewed, false);
      final restored = Note.fromJson(n.toJson());
      expect(restored.previousGeneratedSummaries, n.previousGeneratedSummaries);
      expect(restored.transcriptionProvider, 'cloud');
      expect(restored.previousTranscripts, ['old Tamil text']);
    },
  );
  test(
    'loading an existing note never deletes its draft or changes its audio',
    () {
      final n = Note.fromJson({
        'id': 'old',
        'createdAt': '2026-11-13T10:00:00',
        'audioPath': '/old.wav',
        'summary': 'unsafe old draft',
      });
      expect(n.summary, 'unsafe old draft');
      expect(n.audioPath, '/old.wav');
      expect(n.previousGeneratedSummaries, isEmpty);
      expect(n.transcriptionProvider, '');
    },
  );
}
