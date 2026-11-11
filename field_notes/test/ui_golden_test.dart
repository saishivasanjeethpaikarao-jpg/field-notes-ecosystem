import 'dart:io';
import 'dart:ui' as ui;

import 'package:clock/clock.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:field_notes/main.dart';
import 'package:field_notes/note.dart';

/// The record page renders today's date; pin the clock so goldens are
/// deterministic (fixed to the day the masters were approved).
void testGolden(String name, Future<void> Function(WidgetTester) body) =>
    testWidgets(name,
        (t) => withClock(Clock.fixed(DateTime(2026, 11, 11)), () => body(t)));

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('com.llfbandit.record/messages'),
      (call) async => null,
    );
    // Real licensed fonts so the golden render shows readable labels/icons,
    // not the test placeholder font. Roboto + MaterialIcons ship with the
    // Flutter SDK (same fonts Android uses). Locate the SDK portably:
    // FLUTTER_ROOT when the flutter tool exports it, otherwise walk up from
    // the running test binary (flutter_tester/dart live inside the SDK).
    // Hardcoding an absolute path breaks on any machine but the original
    // dev box (this exact bug failed all 8 goldens on CI).
    String findSdkFonts() {
      final candidates = <String>[
        if (Platform.environment['FLUTTER_ROOT'] != null)
          Platform.environment['FLUTTER_ROOT']!,
      ];
      var dir = File(Platform.resolvedExecutable).parent;
      for (var i = 0; i < 12; i++) {
        candidates.add(dir.path);
        final parent = dir.parent;
        if (parent.path == dir.path) break;
        dir = parent;
      }
      for (final c in candidates) {
        final fonts = '$c/bin/cache/artifacts/material_fonts';
        if (File('$fonts/Roboto-Regular.ttf').existsSync()) return fonts;
      }
      throw StateError('Flutter SDK material_fonts not found from: $candidates');
    }

    final sdkFonts = findSdkFonts();
    final roboto = FontLoader('Roboto')
      ..addFont(File('$sdkFonts/Roboto-Regular.ttf').readAsBytes().then((b) => b.buffer.asByteData()));
    final icons = FontLoader('MaterialIcons')
      ..addFont(File('$sdkFonts/MaterialIcons-Regular.otf').readAsBytes().then((b) => b.buffer.asByteData()));
    await Future.wait([roboto.load(), icons.load()]);
  });

  // Same theme as the real app (buildFieldNotesTheme), with the SDK Roboto
  // font so goldens render readable text.
  Widget app(Widget home) => MaterialApp(
        debugShowCheckedModeBanner: false, // same as the real app
        theme: buildFieldNotesTheme(fontFamily: 'Roboto'),
        home: home,
      );

  void phoneView(WidgetTester tester) {
    tester.view.physicalSize = const Size(1080, 2400);
    tester.view.devicePixelRatio = 3.0;
    addTearDown(tester.view.reset);
  }

  testGolden('home screen renders record UI', (WidgetTester tester) async {
    phoneView(tester);
    await tester.pumpWidget(app(const NotesHomePage()));
    await tester.pumpAndSettle();
    expect(find.text('Tap to record a field visit'), findsOneWidget);
    await expectLater(
        find.byType(NotesHomePage), matchesGoldenFile('home_screen.png'));
  });

  testGolden('recording without pocket mode shows the keep-screen-on warning',
      (WidgetTester tester) async {
    phoneView(tester);
    await tester.pumpWidget(app(const NotesHomePage(
      debugNotes: [],
      debugRecording: true,
      debugPocketMode: false,
    )));
    await tester.pumpAndSettle();
    expect(
        find.textContaining('Keep the screen on'), findsOneWidget);
    await expectLater(find.byType(NotesHomePage),
        matchesGoldenFile('recording_no_pocket.png'));
  });

  testGolden('recovered note is labeled in the list',
      (WidgetTester tester) async {
    phoneView(tester);
    final notes = [
      Note(
          id: 'r1',
          createdAt: DateTime(2026, 11, 11, 8, 5),
          type: 'Field Visit',
          audioPath: '/tmp/recovered.m4a',
          recovered: true),
      Note(
          id: 'n1',
          createdAt: DateTime(2026, 11, 10, 16, 40),
          type: 'Field Visit',
          audioPath: '/tmp/normal.m4a',
          durationSec: 185),
    ];
    await tester.pumpWidget(app(NotesHomePage(debugNotes: notes)));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Notes'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Recovered - 00:00'), findsOneWidget);
    await expectLater(find.byType(NotesHomePage),
        matchesGoldenFile('notes_list_recovered.png'));
  });

  testGolden('settings page shows provider choice and model download',
      (WidgetTester tester) async {
    phoneView(tester);
    await tester.pumpWidget(app(const NotesHomePage(debugNotes: [])));
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.settings_outlined));
    await tester.pumpAndSettle();
    expect(find.textContaining('On-device Whisper tiny'), findsOneWidget);
    expect(find.textContaining('On-device Whisper base'), findsOneWidget);
    await expectLater(find.byType(MaterialApp),
        matchesGoldenFile('settings_sheet.png'));
  });

  testGolden('settings page shows the download control once a model is picked',
      (WidgetTester tester) async {
    phoneView(tester);
    await tester.pumpWidget(app(const NotesHomePage(debugNotes: [])));
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.settings_outlined));
    await tester.pumpAndSettle();
    await tester.tap(find.textContaining('On-device Whisper tiny'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Download model'), findsOneWidget);
    await expectLater(find.byType(MaterialApp),
        matchesGoldenFile('settings_sheet_selected.png'));
  });

  testGolden('note with transcript shows text preview',
      (WidgetTester tester) async {
    phoneView(tester);
    final notes = [
      Note(
          id: 't1',
          createdAt: DateTime(2026, 11, 11, 17, 44),
          type: 'Field Visit',
          audioPath: '/tmp/rec_1.wav',
          durationSec: 198,
          transcript:
              'The groundnut crop in the north plot shows leaf spot. We should spray before Friday and check irrigation.'),
    ];
    await tester.pumpWidget(app(NotesHomePage(debugNotes: notes)));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Notes'));
    await tester.pumpAndSettle();
    expect(find.textContaining('leaf spot'), findsOneWidget);
    await expectLater(find.byType(NotesHomePage),
        matchesGoldenFile('note_with_transcript.png'));
  });

  testGolden('tapping a note opens the review screen with correction tools',
      (WidgetTester tester) async {
    phoneView(tester);
    final notes = [
      Note(
          id: 't2',
          createdAt: DateTime(2026, 11, 11, 17, 44),
          type: 'Field Visit',
          audioPath: '/tmp/rec_2.wav',
          durationSec: 198,
          transcript:
              'The groundnut crop in the north plot shows leaf spot. We should spray before Friday and check irrigation.',
          originalTranscript:
              'The groundnut crop in the north plot shows leaf spot. We should spray before friday and check irrigation.'),
    ];
    await tester.pumpWidget(app(NotesHomePage(debugNotes: notes)));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Notes'));
    await tester.pumpAndSettle();
    await tester.tap(find.byType(ListTile));
    await tester.pumpAndSettle();
    expect(find.text('Review note'), findsOneWidget);
    expect(find.textContaining('Edited - original kept'), findsOneWidget);
    expect(find.textContaining('Dates mentioned'), findsOneWidget);
    await expectLater(find.byType(MaterialApp),
        matchesGoldenFile('review_screen.png'));
  });

  testGolden('sharing a note whose audio was deleted shows an error',
      (WidgetTester tester) async {
    phoneView(tester);
    final notes = [
      Note(
          id: 'n9',
          createdAt: DateTime(2026, 11, 11, 9, 0),
          type: 'Field Visit',
          audioPath: '/tmp/definitely_deleted.m4a',
          durationSec: 60),
    ];
    await tester.pumpWidget(app(NotesHomePage(debugNotes: notes)));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Notes'));
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.ios_share));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.textContaining('audio file for this note is missing'),
        findsOneWidget);
    await expectLater(find.byType(Scaffold).first,
        matchesGoldenFile('share_missing_audio_error.png'));
  });
}
