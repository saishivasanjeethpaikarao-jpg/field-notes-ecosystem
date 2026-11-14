import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:field_notes/note.dart';
import 'package:field_notes/review_screen.dart';

void main() {
  testWidgets('missing local source never offers resume from saved progress', (
    t,
  ) async {
    final n =
        Note(
            id: 'missing',
            createdAt: DateTime(2026, 11, 14),
            type: 'Visit',
            audioPath: '/missing-original.wav',
            transcript: '',
          )
          ..speechJobProvider = 'whisper-tiny'
          ..speechProgress =
              'On-device: 200 of 432 parts saved. Keep the app open; retry resumes if interrupted.';
    await t.pumpWidget(
      MaterialApp(
        home: ReviewScreen(
          note: n,
          canTranscribe: true,
          onSaved: () async {},
          debugDisablePlayback: true,
        ),
      ),
    );
    await t.pumpAndSettle();
    expect(
      find.text(
        'Original recording is missing. Local progress cannot resume without it.',
      ),
      findsOneWidget,
    );
    expect(find.text('Check or resume speech job'), findsNothing);
    expect(find.text('Transcribe now'), findsNothing);
  });
}
