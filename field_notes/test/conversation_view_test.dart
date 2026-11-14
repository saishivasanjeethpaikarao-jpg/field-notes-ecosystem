import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:field_notes/main.dart' show buildFieldNotesTheme;
import 'package:field_notes/note.dart';
import 'package:field_notes/pages/speaker_card.dart';

void main() {
  Future<void> fonts() async {
    for (final name in ['NotoSans', 'NotoSansTelugu', 'NotoSansDevanagari']) {
      final loader = FontLoader(name)
        ..addFont(
          File('assets/fonts/$name-Regular.ttf')
              .readAsBytes()
              .then((b) => b.buffer.asByteData()),
        );
      await loader.load();
    }
  }

  setUp(() async {
    await fonts();
    final root = Platform.environment['FLUTTER_ROOT'] ?? '/tmp/flutter';
    final icons = FontLoader('MaterialIcons')
      ..addFont(
        File(
          '$root/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf',
        ).readAsBytes().then((b) => b.buffer.asByteData()),
      );
    await icons.load();
  });
  Note fixture() =>
      Note(
          id: 'conversation',
          createdAt: DateTime(2026, 11, 14),
          type: 'Field Visit',
          audioPath: '',
          transcript: 'రైతు नमस्ते Hello',
          originalTranscript: 'రైతు नमस्ते Hello',
        )
        ..timedTranscript = 'WEBVTT\n\n00:00:00.000 --> 00:00:02.000\nరైతు\n\n00:00:02.000 --> 00:00:04.000\nनमस्ते\n\n00:00:04.000 --> 00:00:06.000\nHello\n'
        ..speakerSpans = [
          const SpeakerSpan(start: 0, end: 2, speaker: 1),
          const SpeakerSpan(start: 2, end: 4, speaker: 2),
          const SpeakerSpan(start: 4, end: 6, speaker: null, overlap: true),
        ];
  Future<void> show(
    WidgetTester t,
    Note n, {
    double scale = 1,
    String? capture,
  }) async {
    t.view.physicalSize = const Size(1080, 2400);
    t.view.devicePixelRatio = 3;
    addTearDown(t.view.reset);
    final key = GlobalKey();
    await t.pumpWidget(
      RepaintBoundary(
        key: key,
        child: MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: buildFieldNotesTheme(fontFamily: 'NotoSans'),
          home: MediaQuery(
            data: MediaQueryData(
              size: const Size(360, 800),
              textScaler: TextScaler.linear(scale),
            ),
            child: Scaffold(
              appBar: AppBar(title: const Text('Field visit note')),
              body: SingleChildScrollView(
                padding: const EdgeInsets.all(16),
                child: SpeakerCard(note: n, onSaved: () async {}),
              ),
            ),
          ),
        ),
      ),
    );
    await t.pumpAndSettle();
    expect(t.takeException(), isNull);
    if (capture != null && Platform.environment['FIELD_NOTES_CAPTURE'] == '1') {
      await t.runAsync(() async {
        final image =
            await (key.currentContext!.findRenderObject()
                    as RenderRepaintBoundary)
                .toImage(pixelRatio: 3);
        final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
        File('/downloads/$capture.png')
            .writeAsBytesSync(bytes!.buffer.asUint8List());
        image.dispose();
      });
    }
  }

  testWidgets(
    'mixed-script inline turns retain original words and uncertainty',
    (t) async {
      final n = fixture();
      await show(t, n, capture: 'field-notes-conversation-inline');
      expect(find.text('Conversation'), findsOneWidget);
      expect(find.text('Person 1'), findsOneWidget);
      expect(find.text('Person 2'), findsOneWidget);
      expect(find.text('Overlapping voices'), findsOneWidget);
      expect(find.text('రైతు'), findsOneWidget);
      expect(find.text('नमस्ते'), findsOneWidget);
      expect(n.transcript, 'రైతు नमस्ते Hello');
    },
  );
  testWidgets('corrected text is not silently relabelled', (t) async {
    final n = fixture()..transcript = 'Corrected by user';
    await show(t, n);
    expect(
      find.textContaining('corrected transcript is kept below'),
      findsOneWidget,
    );
    expect(n.transcript, 'Corrected by user');
  });
  testWidgets('old note falls back to audio timeline, never guessed words', (
    t,
  ) async {
    final n = fixture()..timedTranscript = '';
    await show(t, n, capture: 'field-notes-conversation-legacy');
    expect(find.text('Voice timeline'), findsOneWidget);
    expect(find.text('రైతు'), findsNothing);
    expect(find.textContaining('words have not been assigned'), findsOneWidget);
  });
  testWidgets('large text wraps speaker labels without overflow', (t) async {
    await show(
      t,
      fixture(),
      scale: 1.6,
      capture: 'field-notes-conversation-large-text',
    );
  });
  testWidgets('long conversation renders bounded turns, preserves all data', (
    t,
  ) async {
    final n = fixture()
      ..timedTranscript = ''
      ..speakerSpans = List.generate(
        400,
        (i) => SpeakerSpan(start: i * 2, end: i * 2 + 2, speaker: i % 2 + 1),
      );
    await show(t, n);
    expect(find.byType(ListTile), findsNWidgets(30));
    expect(find.textContaining('370 remaining'), findsOneWidget);
    expect(n.speakerSpans.length, 400);
  });
}
