import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:field_notes/main.dart' show buildFieldNotesTheme;
import 'package:field_notes/note.dart';
import 'package:field_notes/fn_theme.dart';
import 'package:field_notes/pages/field_context_card.dart';
import 'package:field_notes/pages/speaker_card.dart';

void main() {
  setUp(() async {
    final root = Platform.environment['FLUTTER_ROOT'] ?? '/tmp/flutter';
    for (final f in [
      ('Roboto', '$root/bin/cache/artifacts/material_fonts/Roboto-Regular.ttf'),
      (
        'MaterialIcons',
        '$root/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf',
      ),
    ]) {
      final loader = FontLoader(f.$1)
        ..addFont(File(f.$2).readAsBytes().then((b) => b.buffer.asByteData()));
      await loader.load();
    }
  });
  Future<void> capture(WidgetTester t, GlobalKey key, String name) async {
    if (Platform.environment['FIELD_NOTES_CAPTURE'] != '1') return;
    await t.runAsync(() async {
      final img =
          await (key.currentContext!.findRenderObject()!
                  as RenderRepaintBoundary)
              .toImage(pixelRatio: 3);
      final data = await img.toByteData(format: ui.ImageByteFormat.png);
      File('/downloads/$name.png').writeAsBytesSync(data!.buffer.asUint8List());
      img.dispose();
    });
  }

  Widget frame(GlobalKey key, Widget child) => RepaintBoundary(
    key: key,
    child: MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: buildFieldNotesTheme(fontFamily: 'Roboto'),
      home: Scaffold(
        backgroundColor: FnColors.background,
        appBar: AppBar(
          backgroundColor: FnColors.background,
          title: const Text('Field note'),
        ),
        body: SingleChildScrollView(
          padding: const EdgeInsets.all(16),
          child: child,
        ),
      ),
    ),
  );
  Note note() => Note(
    id: 'visual-fixture',
    createdAt: DateTime(2026, 11, 14, 9),
    type: 'Field Visit',
    audioPath: '',
  );
  testWidgets(
    'phone context loading, consent and error views remain readable',
    (t) async {
      t.view.physicalSize = const Size(1080, 2400);
      t.view.devicePixelRatio = 3;
      addTearDown(t.view.reset);
      final key = GlobalKey(), n = note();
      final completer = Completer<FieldLocation>();
      await t.pumpWidget(
        frame(
          key,
          FieldContextCard(
            note: n,
            onSaved: () async {},
            capture: () => completer.future,
          ),
        ),
      );
      await t.pumpAndSettle();
      await capture(t, key, 'field-notes-photos-location-empty');
      await t.ensureVisible(find.text('Capture current location'));
      await t.tap(find.text('Capture current location'));
      await t.pumpAndSettle();
      await capture(t, key, 'field-notes-location-consent');
      await t.tap(find.text('Capture location'));
      await t.pump(const Duration(milliseconds: 500));
      await t.pump(const Duration(milliseconds: 500));
      expect(find.text('Save your location now?'), findsNothing);
      expect(find.byType(LinearProgressIndicator), findsOneWidget);
      await capture(t, key, 'field-notes-location-loading');
      completer.completeError(
        StateError('Turn on Location on this phone, then try again.'),
      );
      await t.pumpAndSettle();
      expect(find.textContaining('Turn on Location'), findsOneWidget);
      await capture(t, key, 'field-notes-location-error');
    },
  );
  testWidgets(
    'approximate location is clearly marked and voice timeline never invents words',
    (t) async {
      t.view.physicalSize = const Size(1080, 2400);
      t.view.devicePixelRatio = 3;
      addTearDown(t.view.reset);
      final n = note()
        ..placeLabel = 'Sample field'
        ..location = FieldLocation(
          latitude: 17,
          longitude: 78,
          accuracyMeters: 350,
          measuredAt: DateTime(2026, 11, 14, 12),
          savedAt: DateTime(2026, 11, 14, 12),
          approximate: true,
        );
      final key = GlobalKey();
      await t.pumpWidget(
        frame(key, FieldContextCard(note: n, onSaved: () async {})),
      );
      await t.pumpAndSettle();
      await capture(t, key, 'field-notes-location-approximate');
      expect(
        find.textContaining('Approximate - check location'),
        findsOneWidget,
      );
      n.speakerSpans = [
        const SpeakerSpan(start: 0, end: 4, speaker: 1),
        const SpeakerSpan(start: 4, end: 8, speaker: 2),
        const SpeakerSpan(start: 8, end: 9, speaker: null, overlap: true),
        const SpeakerSpan(start: 9, end: 14, speaker: 1),
      ];
      await t.pumpWidget(
        frame(key, SpeakerCard(note: n, onSaved: () async {})),
      );
      await t.pumpAndSettle();
      await t.tap(find.text('View speaker timeline'));
      await t.pumpAndSettle();
      await capture(t, key, 'field-notes-speaker-timeline');
      expect(find.text('Overlapping voices'), findsOneWidget);
    },
  );
  testWidgets(
    'saved photo strip, full preview and remove confirmation are readable',
    (t) async {
      t.view.physicalSize = const Size(1080, 2400);
      t.view.devicePixelRatio = 3;
      addTearDown(t.view.reset);
      final d = Directory.systemTemp.createTempSync('photo-visual');
      addTearDown(() => d.deleteSync(recursive: true));
      final file = File('${d.path}/fixture.png');
      await t.runAsync(() async {
        final r = ui.PictureRecorder();
        final c = ui.Canvas(r);
        c.drawRect(
          const Rect.fromLTWH(0, 0, 900, 600),
          Paint()..color = FnColors.primary,
        );
        c.drawRect(
          const Rect.fromLTWH(0, 250, 900, 90),
          Paint()..color = FnColors.sand,
        );
        c.drawRect(
          const Rect.fromLTWH(500, 0, 90, 600),
          Paint()..color = FnColors.primaryLight,
        );
        final image = await r.endRecording().toImage(900, 600);
        final b = await image.toByteData(format: ui.ImageByteFormat.png);
        image.dispose();
        await file.writeAsBytes(b!.buffer.asUint8List());
      });
      final n = note()
        ..photos.add(
          NotePhoto(
            id: 'visual',
            path: file.path,
            addedAt: DateTime(2026, 11, 14),
          ),
        );
      final key = GlobalKey();
      await t.pumpWidget(frame(key, const SizedBox()));
      await t.runAsync(
        () => precacheImage(FileImage(file), key.currentContext!),
      );
      await t.pumpWidget(
        frame(key, FieldContextCard(note: n, onSaved: () async {})),
      );
      await t.pumpAndSettle();
      await t.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 100)),
      );
      await t.pumpAndSettle();
      await capture(t, key, 'field-notes-photo-strip');
      await t.tap(find.byType(Image).first);
      await t.pumpAndSettle();
      await capture(t, key, 'field-notes-photo-preview');
      await t.tap(find.text('Close'));
      await t.pumpAndSettle();
      await t.tap(find.text('Remove'));
      await t.pumpAndSettle();
      expect(find.text('Remove this photo?'), findsOneWidget);
      await capture(t, key, 'field-notes-photo-remove');
      await t.tap(find.text('Cancel'));
      await t.pumpAndSettle();
      expect(n.photos.length, 1);
    },
  );
  testWidgets('320px large-text context view has no overflow', (t) async {
    t.view.physicalSize = const Size(640, 1600);
    t.view.devicePixelRatio = 2;
    addTearDown(t.view.reset);
    final key = GlobalKey();
    await t.pumpWidget(
      MediaQuery(
        data: const MediaQueryData(textScaler: TextScaler.linear(1.6)),
        child: frame(key, FieldContextCard(note: note(), onSaved: () async {})),
      ),
    );
    await t.pumpAndSettle();
    expect(t.takeException(), isNull);
  });
}
