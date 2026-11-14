import 'dart:io';
import 'dart:convert';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:field_notes/main.dart' show buildFieldNotesTheme;
import 'package:field_notes/note.dart';
import 'package:field_notes/notes_draft.dart';
import 'package:field_notes/pages/structured_notes_card.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    for (final name in ['NotoSans', 'NotoSansTelugu', 'NotoSansDevanagari']) {
      final f = FontLoader(name)
        ..addFont(
          Future.value(
            File('assets/fonts/$name-Regular.ttf')
                .readAsBytesSync()
                .buffer
                .asByteData(),
          ),
        );
      await f.load();
    }
    String sdkRoot() {
      if (Platform.environment['FLUTTER_ROOT'] != null)
        return Platform.environment['FLUTTER_ROOT']!;
      var dir = File(Platform.resolvedExecutable).parent;
      for (var i = 0; i < 12; i++) {
        if (File(
          '${dir.path}/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf',
        ).existsSync())
          return dir.path;
        dir = dir.parent;
      }
      throw StateError('SDK icon font was not found.');
    }

    final icons = FontLoader('MaterialIcons')
      ..addFont(
        Future.value(
          File(
            '${sdkRoot()}/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf',
          ).readAsBytesSync().buffer.asByteData(),
        ),
      );
    await icons.load();
  });
  testWidgets(
    'actual semantic draft consent and quoted review render at320px',
    (t) async {
      final actual = jsonDecode(
        File('test/fixtures/notes_synthetic.json').readAsStringSync(),
      ) as Map<String, dynamic>;
      final source = actual['source'] as String;
      t.view.physicalSize = const Size(960, 2040);
      t.view.devicePixelRatio = 3;
      addTearDown(t.view.reset);
      final n = Note(
        id: 'fixture',
        createdAt: DateTime(2026),
        type: 'Visit',
        audioPath: '',
        transcript: source,
      );
      final key = GlobalKey();
      await t.pumpWidget(
        RepaintBoundary(
          key: key,
          child: MaterialApp(
            debugShowCheckedModeBanner: false,
            theme: buildFieldNotesTheme(fontFamily: 'NotoSans'),
            home: Scaffold(
              body: SafeArea(
                child: SingleChildScrollView(
                  child: StructuredNotesCard(
                    note: n,
                    onSaved: () async {},
                    onDraft: (s) async => NotesDraft.parse(
                      Map<String, dynamic>.from(actual['draft'] as Map),
                      s,
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await t.pumpAndSettle();
      await t.tap(find.text('Draft notes from transcript'));
      await t.pumpAndSettle();
      Future<void> capture(String name) async {
        if (Platform.environment['FIELD_NOTES_CAPTURE'] != '1') return;
        await t.runAsync(() async {
          final image =
              await (key.currentContext!.findRenderObject()
                      as RenderRepaintBoundary)
                  .toImage(pixelRatio: 3);
          final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
          File('/downloads/$name.png')
              .writeAsBytesSync(bytes!.buffer.asUint8List());
          image.dispose();
        });
      }

      await capture('field-notes-ai-text-consent');
      await t.drag(
        find.byType(SingleChildScrollView).last,
        const Offset(0, -1800),
      );
      await t.pumpAndSettle();
      await capture('field-notes-ai-consent-retention-bottom');
      expect(find.textContaining('Your private server caches'), findsOneWidget);
      await t.tap(find.text('Send text and draft'));
      await t.pumpAndSettle();
      expect(find.text('Review AI draft'), findsOneWidget);
      await capture('field-notes-ai-quoted-review');
      await t.scrollUntilVisible(
        find.text('Apply as unreviewed draft'),
        160,
        scrollable: find.byType(Scrollable).last,
      );
      await t.pumpAndSettle();
      await capture('field-notes-ai-review-actions');
      expect(t.takeException(), isNull);
      expect(find.text('Apply as unreviewed draft'), findsOneWidget);
      expect(n.findings, '');
      await t.pumpWidget(const SizedBox.shrink());
      await t.pumpAndSettle();
    },
  );
}
