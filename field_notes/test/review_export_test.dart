import 'package:field_notes/note.dart';
import 'package:field_notes/review_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets(
    'dirty export saves first, failed save neither exports nor changes stored note',
    (t) async {
      final note = Note(
        id: 'fixture',
        createdAt: DateTime(2026, 11, 12),
        type: 'Visit',
        audioPath: '',
        transcript: 'Original',
      );
      var fail = true;
      var exports = 0;
      await t.pumpWidget(
        MaterialApp(
          home: ReviewScreen(
            note: note,
            canTranscribe: false,
            onSaved: () async {
              if (fail) throw StateError('fixture disk');
            },
            onExport: () {
              exports++;
            },
            debugDisablePlayback: true,
          ),
        ),
      );
      await t.pumpAndSettle();
      await t.scrollUntilVisible(
        find.text('Draft transcript'),
        120,
        scrollable: find.byWidgetPredicate(
          (w) => w is Scrollable && w.restorationId != 'editable',
        ),
      );
      await t.pumpAndSettle();
      await t.enterText(find.byType(TextField).first, 'Changed');
      await t.pump();
      await t.scrollUntilVisible(
        find.text('Export / WhatsApp'),
        80,
        scrollable: find.byWidgetPredicate(
          (w) => w is Scrollable && w.restorationId != 'editable',
        ),
      );
      await t.tap(find.text('Export / WhatsApp'));
      await t.pumpAndSettle();
      expect(find.text('Save edits before sharing?'), findsOneWidget);
      await t.tap(find.text('Keep editing'));
      await t.pumpAndSettle();
      expect(exports, 0);
      expect(note.transcript, 'Original');
      await t.scrollUntilVisible(
        find.text('Export / WhatsApp'),
        80,
        scrollable: find.byWidgetPredicate(
          (w) => w is Scrollable && w.restorationId != 'editable',
        ),
      );
      await t.tap(find.text('Export / WhatsApp'));
      await t.pumpAndSettle();
      await t.tap(find.text('Save and continue'));
      await t.pumpAndSettle();
      expect(exports, 0);
      expect(note.transcript, 'Original');
      expect(find.text('Changed'), findsOneWidget);
      fail = false;
      await t.scrollUntilVisible(
        find.text('Export / WhatsApp'),
        80,
        scrollable: find.byWidgetPredicate(
          (w) => w is Scrollable && w.restorationId != 'editable',
        ),
      );
      await t.tap(find.text('Export / WhatsApp'));
      await t.pumpAndSettle();
      await t.tap(find.text('Save and continue'));
      await t.pumpAndSettle();
      expect(exports, 1);
      expect(note.transcript, 'Changed');
      expect(note.reviewed, true);
      t
          .state<ScaffoldMessengerState>(find.byType(ScaffoldMessenger))
          .removeCurrentSnackBar();
      await t.pumpAndSettle();
    },
  );
}
