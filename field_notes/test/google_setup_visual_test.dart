import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:field_notes/main.dart' show buildFieldNotesTheme;
import 'package:field_notes/pages/google_setup_page.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    for (final name in ['NotoSans', 'NotoSansTelugu', 'NotoSansDevanagari']) {
      await (FontLoader(name)..addFont(
            File('assets/fonts/$name-Regular.ttf')
                .readAsBytes()
                .then((b) => b.buffer.asByteData()),
          ))
          .load();
    }
    var dir = File(Platform.resolvedExecutable).parent;
    for (var i = 0; i < 12; i++) {
      final p = File(
        '${dir.path}/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf',
      );
      if (p.existsSync()) {
        await (FontLoader(
          'MaterialIcons',
        )..addFont(p.readAsBytes().then((b) => b.buffer.asByteData()))).load();
        break;
      }
      dir = dir.parent;
    }
  });
  testWidgets(
    'setup320px large text stays scrollable with service results and actions',
    (t) async {
      t.view.physicalSize = const Size(960, 2040);
      t.view.devicePixelRatio = 3;
      addTearDown(t.view.reset);
      final key = GlobalKey();
      await t.pumpWidget(
        RepaintBoundary(
          key: key,
          child: MaterialApp(
            debugShowCheckedModeBanner: false,
            theme: buildFieldNotesTheme(fontFamily: 'NotoSans'),
            builder: (context, child) => MediaQuery(
              data: MediaQuery.of(context)
                  .copyWith(textScaler: TextScaler.linear(1.3)),
              child: child!,
            ),
            home: GoogleSetupPage(
              initialStatus: 'App: Not signed in\nCloud: Not connected\nCalendar: Not connected',
              connect: (_, __) async => 'App: field@example.invalid\nCloud: Pending - finish Google permission\nCalendar: Connected as field@example.invalid',
            ),
          ),
        ),
      );
      await t.pumpAndSettle();
      Future<void> capture(String name) async {
        if (Platform.environment['FIELD_NOTES_CAPTURE'] != '1') return;
        await t.runAsync(() async {
          final image =
              await (key.currentContext!.findRenderObject()
                      as RenderRepaintBoundary)
                  .toImage(pixelRatio: 3);
          final data = await image.toByteData(format: ui.ImageByteFormat.png);
          File('/downloads/$name.png')
              .writeAsBytesSync(data!.buffer.asUint8List());
          image.dispose();
        });
      }

      await capture('field-notes-google-setup-top');
      await t.scrollUntilVisible(
        find.text('Continue with Google'),
        180,
        scrollable: find.byType(Scrollable).last,
      );
      await t.pumpAndSettle();
      await capture('field-notes-google-setup-actions');
      await t.tap(find.text('Continue with Google'));
      await t.pumpAndSettle();
      await t.scrollUntilVisible(
        find.textContaining('Cloud: Pending'),
        -120,
        scrollable: find.byType(Scrollable).last,
      );
      await t.pumpAndSettle();
      await capture('field-notes-google-setup-result');
      expect(t.takeException(), isNull);
      expect(find.textContaining('Cloud: Pending'), findsOneWidget);
      await t.pumpWidget(const SizedBox.shrink());
      await t.pumpAndSettle();
    },
  );
}
