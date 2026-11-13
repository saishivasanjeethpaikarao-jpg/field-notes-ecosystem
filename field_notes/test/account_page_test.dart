import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:field_notes/app_account.dart';
import 'package:field_notes/main.dart' show buildFieldNotesTheme;
import 'package:field_notes/pages/account_page.dart';
import 'package:field_notes/pages/calendar_review.dart';
import 'package:field_notes/google_calendar.dart';

import 'app_account_test.dart' show TestAuth;

void main() {
  setUp(() async {
    final root = Platform.environment['FLUTTER_ROOT'] ?? '/tmp/flutter';
    final loader = FontLoader('Roboto')
      ..addFont(
        File('$root/bin/cache/artifacts/material_fonts/Roboto-Regular.ttf')
            .readAsBytes()
            .then((b) => b.buffer.asByteData()),
      );
    final icons = FontLoader('MaterialIcons')
      ..addFont(
        File(
          '$root/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf',
        ).readAsBytes().then((b) => b.buffer.asByteData()),
      );
    await Future.wait([loader.load(), icons.load()]);
  });
  testWidgets(
    'phone login keeps app-password wording, reset and Google reachable with keyboard',
    (t) async {
      t.view.physicalSize = const Size(1080, 2400);
      t.view.devicePixelRatio = 3;
      addTearDown(t.view.reset);
      final key = GlobalKey();
      final auth = TestAuth();
      final a = AppAccount(auth: auth);
      var leaving = false;
      await t.pumpWidget(
        MaterialApp(
          theme: buildFieldNotesTheme(fontFamily: 'Roboto'),
          home: RepaintBoundary(
            key: key,
            child: AccountPage(
              account: a,
              beforeLeaving: () async {
                leaving = true;
                return true;
              },
            ),
          ),
        ),
      );
      await t.pumpAndSettle();
      expect(find.text('On this phone'), findsOneWidget);
      expect(find.textContaining('Anyone using'), findsOneWidget);
      if (Platform.environment['FIELD_NOTES_CAPTURE'] == '1') {
        await t.pump(const Duration(seconds: 1));
        await t.runAsync(() async {
          final img =
              await (key.currentContext!.findRenderObject()!
                      as RenderRepaintBoundary)
                  .toImage(pixelRatio: 3);
          final data = await img.toByteData(format: ui.ImageByteFormat.png);
          File('/downloads/field-notes-account-phone.png')
              .writeAsBytesSync(data!.buffer.asUint8List());
          img.dispose();
        });
      }
      final pw = find.byType(TextField).last;
      await t.ensureVisible(pw);
      await t.tap(pw);
      await t.enterText(pw, 'synthetic-password');
      t.view.viewInsets = const FakeViewPadding(bottom: 900);
      await t.pumpAndSettle();
      final google = find.text('Continue with Google');
      await t.scrollUntilVisible(
        google,
        80,
        scrollable: find.byType(Scrollable).first,
      );
      expect(t.getRect(google).bottom, lessThanOrEqualTo(500));
      t.view.viewInsets = const FakeViewPadding();
      await t.pumpAndSettle();
      await t.ensureVisible(find.text('Forgot password?'));
      await t.tap(find.text('Forgot password?'));
      await t.pumpAndSettle();
      expect(auth.resetEmail, '');
      expect(leaving, isFalse);
      await t.pumpWidget(const SizedBox());
      a.dispose();
    },
  );
  testWidgets('Calendar review phone visual', (t) async {
    t.view.physicalSize = const Size(1080, 2400);
    t.view.devicePixelRatio = 3;
    addTearDown(t.view.reset);
    final key = GlobalKey();
    await t.pumpWidget(
      MaterialApp(
        theme: buildFieldNotesTheme(fontFamily: 'Roboto'),
        home: RepaintBoundary(
          key: key,
          child: Scaffold(
            body: CalendarReviewDialog(
              original: NoteCalendarEvent(
                title: 'Synthetic field visit',
                description: 'Reviewed details only.\n\nRecorded with Field Notes (60 min).',
                start: DateTime(2026, 11, 13, 10),
                end: DateTime(2026, 11, 13, 11),
              ),
              email: 'sample@example.invalid',
            ),
          ),
        ),
      ),
    );
    await t.pumpAndSettle();
    if (Platform.environment['FIELD_NOTES_CAPTURE'] == '1') {
      await t.runAsync(() async {
        final img =
            await (key.currentContext!.findRenderObject()!
                    as RenderRepaintBoundary)
                .toImage(pixelRatio: 3);
        final data = await img.toByteData(format: ui.ImageByteFormat.png);
        File('/downloads/field-notes-calendar-review-phone.png')
            .writeAsBytesSync(data!.buffer.asUint8List());
        img.dispose();
      });
    }
  });
}
