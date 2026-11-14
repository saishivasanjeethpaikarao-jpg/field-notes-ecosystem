import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:field_notes/main.dart';
import 'package:field_notes/pages/settings_page.dart';

void main() {
  for (final width in [390, 320]) {
    testWidgets(
      'Dragonfly is additive inactive and cannot change current provider at $width',
      (t) async {
        t.view.physicalSize = Size(width * 3.0, 2532);
        t.view.devicePixelRatio = 3;
        addTearDown(t.view.reset);
        String findFonts() {
          var folder = File(Platform.resolvedExecutable).parent;
          final roots = <String>[
            if (Platform.environment['FLUTTER_ROOT'] != null)
              Platform.environment['FLUTTER_ROOT']!,
          ];
          for (var i = 0; i < 12; i++) {
            roots.add(folder.path);
            folder = folder.parent;
          }
          for (final root in roots) {
            final path = '$root/bin/cache/artifacts/material_fonts';
            if (File('$path/Roboto-Regular.ttf').existsSync()) return path;
          }
          throw StateError('Flutter material fonts not found');
        }

        final fonts = findFonts();
        await (FontLoader('Roboto')..addFont(
              Future.value(
                File('$fonts/Roboto-Regular.ttf')
                    .readAsBytesSync()
                    .buffer
                    .asByteData(),
              ),
            ))
            .load();
        await (FontLoader('MaterialIcons')..addFont(
              Future.value(
                File('$fonts/MaterialIcons-Regular.otf')
                    .readAsBytesSync()
                    .buffer
                    .asByteData(),
              ),
            ))
            .load();
        String selected = 'cloud';
        final key = GlobalKey();
        Widget build() => MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: buildFieldNotesTheme(fontFamily: 'Roboto'),
          home: RepaintBoundary(
            key: key,
            child: TranscriptionSettingsPage(
              providerId: selected,
              cloudConfigured: true,
              modelInstalled: const {},
              downloadingModelId: null,
              downloadProgress: null,
              onSetProvider: (v) {
                selected = v;
              },
              onDownloadModel: (_) {},
            ),
          ),
        );
        await t.pumpWidget(build());
        await t.pumpAndSettle();
        expect(
          find.text('Cloud transcription (private service)'),
          findsOneWidget,
        );
        expect(
          find.text('Gemini - non-sensitive professional speech'),
          findsOneWidget,
        );
        await t.scrollUntilVisible(
          find.text('Dragonfly - private test'),
          150,
          scrollable: find.byType(Scrollable).first,
        );
        await t.tap(find.text('Dragonfly - private test'));
        await t.pumpAndSettle();
        expect(selected, 'cloud');
        await t.pumpWidget(build());
        await t.pumpAndSettle();
        await t.scrollUntilVisible(
          find.text('Dragonfly - private test'),
          100,
          scrollable: find.byType(Scrollable).first,
        );
        expect(
          find.textContaining('Recording uploads are not enabled'),
          findsOneWidget,
        );
        expect(t.takeException(), isNull);
        final boundary =
            key.currentContext!.findRenderObject() as RenderRepaintBoundary;
        await t.runAsync(() async {
          final image = await boundary.toImage(pixelRatio: 1);
          final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
          final out = await Directory.systemTemp.createTemp(
            'dragonfly-visual-',
          );
          await File('${out.path}/settings-inactive-$width.png')
              .writeAsBytes(bytes!.buffer.asUint8List());
          await out.delete(recursive: true);
        });
      },
    );
  }
}
