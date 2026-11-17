import 'dart:io';
import 'dart:convert';

import 'package:clock/clock.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:field_notes/main.dart';
import 'package:field_notes/note.dart';
import 'package:field_notes/gemini_transcription.dart';
import 'package:field_notes/dragonfly_transcription.dart';

import 'audio_playback_test.dart' show makeWavBytes;

/// The record page renders today's date; pin the clock so goldens are
/// deterministic (fixed to the day the masters were approved).
/// Golden master names are variant-specific: the shipping build sets
/// DRAGONFLY_RECORDING_UPLOADS=true, which changes the Dragonfly provider
/// row copy (settings_page.dart). Screens showing that row need separate
/// masters per variant; screens that render identically in both keep a
/// single master. Never rebless one variant with the other's pixels.
String variantGolden(String base) => dragonflyUploadsEnabled
    ? base.replaceAll('.png', '_uploads.png')
    : base;

void testGolden(String name, Future<void> Function(WidgetTester) body) =>
    testWidgets(
      name,
      (t) => withClock(Clock.fixed(DateTime(2026, 11, 11)), () => body(t)),
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // Frozen PNG masters are stored as base64 because the authenticated web
  // upload endpoint rejected binary commits. This only changes storage:
  // comparison still uses the same full-resolution, pixel-identical PNG.
  goldenFileComparator = _FrozenMasterComparator(
    (goldenFileComparator as LocalFileComparator).basedir.resolve(
      'ui_golden_test.dart',
    ),
  );

  setUp(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (call) async => Directory.systemTemp.path,
        );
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
      throw StateError(
        'Flutter SDK material_fonts not found from: $candidates',
      );
    }

    final sdkFonts = findSdkFonts();
    final roboto = FontLoader('Roboto')
      ..addFont(
        File('$sdkFonts/Roboto-Regular.ttf')
            .readAsBytes()
            .then((b) => b.buffer.asByteData()),
      );
    final icons = FontLoader('MaterialIcons')
      ..addFont(
        File('$sdkFonts/MaterialIcons-Regular.otf')
            .readAsBytes()
            .then((b) => b.buffer.asByteData()),
      );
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

  testGolden('Dragonfly consent accessible preview', (tester) async {
    if (!dragonflyUploadsEnabled) return;
    tester.view.physicalSize = const Size(960, 1800);
    tester.view.devicePixelRatio = 3;
    tester.platformDispatcher.textScaleFactorTestValue = 1.6;
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await tester.pumpWidget(app(NotesHomePage(debugNotes: [])));
    await tester.pumpAndSettle();
    final dynamic state = tester.state(find.byType(NotesHomePage));
    state.debugConfigureCloud(endpoint: 'https://test', token: 'fake');
    final Future<void> pending = state.debugSelectProvider('dragonfly');
    await tester.pumpAndSettle();
    expect(find.text('Use Dragonfly?'), findsOneWidget);
    expect(find.textContaining('zero retention'), findsOneWidget);
    await expectLater(
      find.byType(MaterialApp),
      matchesGoldenFile('dragonfly_consent_accessible.png'),
    );
    await tester.drag(
      find.byType(SingleChildScrollView).last,
      const Offset(0, -2500),
    );
    await tester.pumpAndSettle();
    await expectLater(
      find.byType(MaterialApp),
      matchesGoldenFile('dragonfly_consent_accessible_bottom.png'),
    );
    await tester.tap(find.text('Not now'));
    await tester.pumpAndSettle();
    await pending;
  });

  testGolden(
    'Gemini requires independent notice; cancel uploads nothing; agree only saves consent',
    (tester) async {
      phoneView(tester);
      final dir = Directory.systemTemp.createTempSync('fn_gemini_ui');
      addTearDown(() => dir.deleteSync(recursive: true));
      addTearDown(() => GeminiTranscriptionProvider.debugRequest = null);
      final paths = <String>[];
      GeminiTranscriptionProvider.debugRequest = (path, h, b) async {
        paths.add(path);
        expect(b, isNull);
        return {'status': 'accepted'};
      };
      await tester.pumpWidget(
        app(NotesHomePage(debugNotes: [], debugDirectory: dir)),
      );
      await tester.pumpAndSettle();
      final dynamic state = tester.state(find.byType(NotesHomePage));
      state.debugConfigureCloud(endpoint: 'https://test', token: 'fake');
      await tester.tap(find.byIcon(Icons.settings_outlined));
      await tester.pumpAndSettle();
      await Scrollable.ensureVisible(
        tester.element(find.byIcon(Icons.graphic_eq)),
        alignment: 0.5,
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byIcon(Icons.graphic_eq));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Gemini - non-sensitive professional speech'));
      await tester.pumpAndSettle();
      expect(find.text('Use Gemini?'), findsOneWidget);
      expect(find.textContaining('human reviewers'), findsOneWidget);
      expect(paths, isEmpty);
      await expectLater(
        find.byType(MaterialApp),
        matchesGoldenFile(variantGolden('gemini_consent.png')),
      );
      await tester.tap(find.text('Not now'));
      await tester.pumpAndSettle();
      expect(paths, isEmpty);
      await tester.runAsync(() async {
        await tester.tap(
          find.text('Gemini - non-sensitive professional speech'),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('I agree for my recordings'));
        await tester.pumpAndSettle();
        await Future.delayed(const Duration(milliseconds: 150));
      });
      await tester.pumpAndSettle();
      expect(paths, ['consent']);
      expect(
        (await tester.runAsync(
          () => SettingsStore(dir: dir).load(),
        ))!['geminiConsent'],
        geminiConsentVersion,
      );
    },
  );

  testGolden('Gemini long-job review shows retained partial draft and pause', (
    tester,
  ) async {
    phoneView(tester);
    final n = Note(
      id: 'long-progress',
      createdAt: DateTime(2026, 11, 11, 9),
      type: 'Field Visit',
      audioPath: '/source.wav',
      speechJobProvider: 'gemini',
      speechProgress: '2/13 sections complete. Keep Field Notes open to continue; closing preserves progress.',
      speechPartialTranscript: '[0:00-5:00; overlapping boundary, check repeated words]\nDraft from the first section. Review against the original audio.',
    );
    final dir = Directory.systemTemp.createTempSync('fn_progress_ui');
    addTearDown(() => dir.deleteSync(recursive: true));
    final f = File('${dir.path}/source.wav');
    f.writeAsBytesSync(makeWavBytes());
    n.audioPath = f.path;
    await tester.pumpWidget(
      app(NotesHomePage(debugNotes: [n], debugDirectory: dir)),
    );
    await tester.pumpAndSettle();
    final dynamic state = tester.state(find.byType(NotesHomePage));
    state.debugConfigureCloud(endpoint: 'https://test', token: 'fake');
    await tester.tap(find.byKey(const Key('note-card-long-progress')));
    await tester.pumpAndSettle();
    expect(find.text('Pause remaining transcription'), findsOneWidget);
    expect(find.textContaining('Transcription is off'), findsNothing);
    await tester.scrollUntilVisible(
      find.text('Check or resume speech job'),
      100,
      scrollable: find.byWidgetPredicate(
        (w) => w is Scrollable && w.restorationId != 'editable',
      ),
    );
    expect(find.text('Check or resume speech job'), findsOneWidget);
    expect(find.text('Transcribe now'), findsNothing);
    await expectLater(
      find.byType(MaterialApp),
      matchesGoldenFile('gemini_progress.png'),
    );
  });

  testGolden('Gemini consent remains usable at320px with large text', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(960, 1800);
    tester.view.devicePixelRatio = 3;
    tester.platformDispatcher.textScaleFactorTestValue = 1.6;
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await tester.pumpWidget(app(const NotesHomePage(debugNotes: [])));
    await tester.pumpAndSettle();
    final dynamic state = tester.state(find.byType(NotesHomePage));
    state.debugConfigureCloud(endpoint: 'https://test', token: 'fake');
    await tester.tap(find.byIcon(Icons.settings_outlined));
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
      find.byIcon(Icons.graphic_eq),
      100,
      scrollable: find.byType(Scrollable).last,
    );
    await Scrollable.ensureVisible(
      tester.element(find.byIcon(Icons.graphic_eq)),
      alignment: 0.5,
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.graphic_eq));
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
      find.text('Gemini - non-sensitive professional speech'),
      100,
      scrollable: find.byType(Scrollable).last,
    );
    await tester.ensureVisible(
      find.text('Gemini - non-sensitive professional speech'),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Gemini - non-sensitive professional speech'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    await expectLater(
      find.byType(MaterialApp),
      matchesGoldenFile('gemini_consent_accessible.png'),
    );
    await tester.tap(find.text('Not now'));
    await tester.pumpAndSettle();
    expect(find.text('I agree for my recordings'), findsNothing);
  });

  testGolden('home screen renders record UI', (WidgetTester tester) async {
    phoneView(tester);
    await tester.pumpWidget(app(const NotesHomePage()));
    await tester.pumpAndSettle();
    // Home now lands on Notes; open Record through the dock's center button.
    await tester.tap(find.text('RECORD'));
    await tester.pumpAndSettle();
    expect(find.text('Tap the mic to record a field visit'), findsOneWidget);
    await expectLater(
      find.byType(NotesHomePage),
      matchesGoldenFile('home_screen.png'),
    );
  });

  testGolden('recording without pocket mode shows the keep-screen-on warning', (
    WidgetTester tester,
  ) async {
    phoneView(tester);
    await tester.pumpWidget(
      app(
        const NotesHomePage(
          debugNotes: [],
          debugRecording: true,
          debugPocketMode: false,
          debugInitialTab: 0,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(
      find.textContaining('Keep the screen on', skipOffstage: false),
      findsOneWidget,
    );
    await expectLater(
      find.byType(NotesHomePage),
      matchesGoldenFile('recording_no_pocket.png'),
    );
  });

  testGolden('recovered note is labeled in the list', (
    WidgetTester tester,
  ) async {
    phoneView(tester);
    final notes = [
      Note(
        id: 'r1',
        createdAt: DateTime(2026, 11, 11, 8, 5),
        type: 'Field Visit',
        audioPath: '/tmp/recovered.m4a',
        recovered: true,
      ),
      Note(
        id: 'n1',
        createdAt: DateTime(2026, 11, 10, 16, 40),
        type: 'Field Visit',
        audioPath: '/tmp/normal.m4a',
        durationSec: 185,
      ),
    ];
    await tester.pumpWidget(app(NotesHomePage(debugNotes: notes)));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Notes'));
    await tester.pumpAndSettle();
    expect(find.text('Recovered'), findsOneWidget);
    await expectLater(
      find.byType(NotesHomePage),
      matchesGoldenFile('notes_list_recovered.png'),
    );
  });

  testGolden('settings page shows provider choice and model download', (
    WidgetTester tester,
  ) async {
    phoneView(tester);
    await tester.pumpWidget(app(const NotesHomePage(debugNotes: [])));
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.settings_outlined));
    await tester.pumpAndSettle();
    // Main Settings is short: entry rows only, no provider list.
    expect(
      find.textContaining('On-device Whisper tiny', skipOffstage: false),
      findsNothing,
    );
    await expectLater(
      find.byType(MaterialApp),
      matchesGoldenFile('settings_main.png'),
    );
    await Scrollable.ensureVisible(
      tester.element(find.byIcon(Icons.graphic_eq)),
      alignment: 0.5,
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.graphic_eq));
    await tester.pumpAndSettle();
    expect(
      find.textContaining('On-device Whisper tiny', skipOffstage: false),
      findsOneWidget,
    );
    expect(
      find.textContaining('On-device Whisper base', skipOffstage: false),
      findsOneWidget,
    );
    await expectLater(
      find.byType(MaterialApp),
      matchesGoldenFile(variantGolden('settings_sheet.png')),
    );
  });

  testGolden(
    'settings page shows the download control once a model is picked',
    (WidgetTester tester) async {
      phoneView(tester);
      await tester.pumpWidget(app(const NotesHomePage(debugNotes: [])));
      await tester.pumpAndSettle();
      await tester.tap(find.byIcon(Icons.settings_outlined));
      await tester.pumpAndSettle();
      await Scrollable.ensureVisible(
        tester.element(find.byIcon(Icons.graphic_eq)),
        alignment: 0.5,
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byIcon(Icons.graphic_eq));
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(
        find.textContaining('On-device Whisper tiny', skipOffstage: false),
        80,
        scrollable: find.byType(Scrollable).last,
      );
      await tester.ensureVisible(
        find.textContaining('On-device Whisper tiny', skipOffstage: false),
      );
      await tester.pumpAndSettle();
      await tester.tap(
        find.textContaining('On-device Whisper tiny', skipOffstage: false),
      );
      await tester.pumpAndSettle();
      expect(
        find.textContaining('Download model', skipOffstage: false),
        findsOneWidget,
      );
      await expectLater(
        find.byType(MaterialApp),
        matchesGoldenFile(variantGolden('settings_sheet_selected.png')),
      );
    },
  );

  testGolden('note with transcript shows text preview', (
    WidgetTester tester,
  ) async {
    phoneView(tester);
    final notes = [
      Note(
        id: 't1',
        createdAt: DateTime(2026, 11, 11, 17, 44),
        type: 'Field Visit',
        audioPath: '/tmp/rec_1.wav',
        durationSec: 198,
        transcript: 'The groundnut crop in the north plot shows leaf spot. We should spray before Friday and check irrigation.',
      ),
    ];
    await tester.pumpWidget(app(NotesHomePage(debugNotes: notes)));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Notes'));
    await tester.pumpAndSettle();
    expect(find.textContaining('leaf spot'), findsOneWidget);
    await expectLater(
      find.byType(NotesHomePage),
      matchesGoldenFile('note_with_transcript.png'),
    );
  });

  testGolden('tapping a note opens the review screen with correction tools', (
    WidgetTester tester,
  ) async {
    phoneView(tester);
    final notes = [
      Note(
        id: 't2',
        createdAt: DateTime(2026, 11, 11, 17, 44),
        type: 'Field Visit',
        audioPath: '/tmp/rec_2.wav',
        durationSec: 198,
        transcript: 'The groundnut crop in the north plot shows leaf spot. We should spray before Friday and check irrigation.',
        originalTranscript: 'The groundnut crop in the north plot shows leaf spot. We should spray before friday and check irrigation.',
      ),
    ];
    await tester.pumpWidget(app(NotesHomePage(debugNotes: notes)));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Notes'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('note-card-t2')));
    await tester.pumpAndSettle();
    expect(find.text('Field visit note'), findsOneWidget);
    // Both status and date tools remain reachable after adding note tools.
    await tester.scrollUntilVisible(
      find.textContaining('Edited - original transcript kept'),
      120,
      scrollable: find.byWidgetPredicate(
        (w) => w is Scrollable && w.restorationId != 'editable',
      ),
    );
    expect(
      find.textContaining('Edited - original transcript kept'),
      findsOneWidget,
    );
    await tester.scrollUntilVisible(
      find.textContaining('Dates mentioned'),
      120,
      scrollable: find.byWidgetPredicate(
        (w) => w is Scrollable && w.restorationId != 'editable',
      ),
    );
    expect(find.textContaining('Dates mentioned'), findsOneWidget);
    // Back to the top so the golden shows the recording card.
    await tester.drag(find.byType(ListView).first, const Offset(0, 800));
    await tester.pumpAndSettle();
    expect(find.text('Recording'), findsOneWidget);
    // The audio file does not exist here: no "kept" claim may appear.
    expect(find.text('Original audio kept'), findsNothing);
    expect(
      find.text('The original recording is missing from this phone.'),
      findsOneWidget,
    );
    await expectLater(
      find.byType(MaterialApp),
      matchesGoldenFile('review_screen.png'),
    );
  });

  testGolden('recorded audio review has visible play share and save controls', (
    tester,
  ) async {
    phoneView(tester);
    final dir = Directory.systemTemp.createTempSync('fn_review_golden');
    final audio = File('${dir.path}/rec.wav')
      ..writeAsBytesSync(makeWavBytes(seconds: 13));
    final note = Note(
      id: 'audio-review',
      createdAt: DateTime(2026, 11, 12, 12, 19),
      type: 'Field Visit',
      audioPath: audio.path,
      durationSec: 13,
    );
    await tester.pumpWidget(app(NotesHomePage(debugNotes: [note])));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Notes'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('note-card-audio-review')));
    await tester.pumpAndSettle();
    expect(find.text('Play'), findsOneWidget);
    expect(find.text('Share'), findsOneWidget);
    expect(find.text('Save audio'), findsOneWidget);
    expect(find.text('Original audio kept'), findsOneWidget);
    await expectLater(
      find.byType(MaterialApp),
      matchesGoldenFile('review_recording.png'),
    );
    await tester.tap(find.text('Photos & place'));
    await tester.pumpAndSettle();
    await expectLater(
      find.byType(MaterialApp),
      matchesGoldenFile('note_photos_sheet.png'),
    );
    await tester.tap(find.byTooltip('Close'));
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
      find.text('Conversation'),
      150,
      scrollable: find.byWidgetPredicate(
        (w) => w is Scrollable && w.restorationId != 'editable',
      ),
    );
    await tester.scrollUntilVisible(
      find.text('Add speaker labels'),
      100,
      scrollable: find.byWidgetPredicate(
        (w) => w is Scrollable && w.restorationId != 'editable',
      ),
    );
    expect(find.text('Add speaker labels'), findsOneWidget);
    await expectLater(
      find.byType(MaterialApp),
      matchesGoldenFile('note_speakers_sheet.png'),
    );

    await tester.pumpWidget(const SizedBox());
    dir.deleteSync(recursive: true);
  });

  testGolden('sharing a note whose audio was deleted shows an error', (
    WidgetTester tester,
  ) async {
    phoneView(tester);
    final notes = [
      Note(
        id: 'n9',
        createdAt: DateTime(2026, 11, 11, 9, 0),
        type: 'Field Visit',
        audioPath: '/tmp/definitely_deleted.m4a',
        durationSec: 60,
      ),
    ];
    await tester.pumpWidget(app(NotesHomePage(debugNotes: notes)));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Notes'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Note actions'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Export or share'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Original audio (WAV / M4A)'));
    await tester.pumpAndSettle();
    await tester.runAsync(
      () => tester.tap(find.widgetWithText(FilledButton, 'Share')),
    );
    await tester.pump(const Duration(milliseconds: 400));
    await tester.runAsync(
      () => Future.delayed(const Duration(milliseconds: 150)),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('Some recordings are missing'), findsOneWidget);
    await expectLater(
      find.byType(Scaffold).first,
      matchesGoldenFile('share_missing_audio_error.png'),
    );
  });
}

class _FrozenMasterComparator extends LocalFileComparator {
  _FrozenMasterComparator(super.testFile);
  @override
  Future<List<int>> getGoldenBytes(Uri golden) async {
    final encoded = File.fromUri(basedir.resolve('${golden.path}.b64'));
    final pieces =
        encoded.parent
            .listSync()
            .whereType<File>()
            .where((f) => f.path.startsWith('${encoded.path}.'))
            .toList()
          ..sort((a, b) => a.path.compareTo(b.path));
    if (pieces.isNotEmpty)
      return base64Decode(
        pieces.map((f) => f.readAsStringSync().trim()).join(),
      );
    if (encoded.existsSync()) {
      return base64Decode(
        (await encoded.readAsString()).replaceAll(RegExp(r'\s'), ''),
      );
    }
    return super.getGoldenBytes(golden);
  }
}
