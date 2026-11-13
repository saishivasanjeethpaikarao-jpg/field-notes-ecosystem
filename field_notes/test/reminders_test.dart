import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:field_notes/note.dart';
import 'package:field_notes/notifications.dart';
import 'package:field_notes/review_screen.dart';

Note _note() => Note(
      id: 'note-1',
      createdAt: DateTime(2026, 11, 10, 9, 30),
      type: 'Field Visit',
      audioPath: '/tmp/nope.wav',
      summary: 'Bought cotton seeds',
    );

Widget _app(Widget child) => MaterialApp(home: child);

void main() {
  test('missed reminder notification names the note and due time', () async {
    final events = <String>[];
    FieldNotesNotifications.debugSink = (t, b) => events.add('$t|$b');
    addTearDown(() => FieldNotesNotifications.debugSink = null);
    await FieldNotesNotifications()
        .notifyMissedReminder(1, 'Bought cotton seeds', DateTime(2026, 11, 12, 9));
    expect(events.single, startsWith('Missed reminder|Bought cotton seeds'));
    expect(events.single, contains('was due'));
  });

  testWidgets('overdue reminder shows as overdue, not as set', (tester) async {
    final note = _note()..reminderAt = DateTime.now().subtract(const Duration(hours: 2));
    await tester.pumpWidget(_app(ReviewScreen(
      note: note,
      canTranscribe: false,
      onSaved: () async {},
      debugDisablePlayback: true,
      onSetReminder: (w) async => true,
      onClearReminder: () async {},
    )));
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(find.textContaining('overdue'), 80,
        scrollable: find.byWidgetPredicate((w) => w is Scrollable && w.restorationId != 'editable'));
    expect(find.textContaining('Reminder was due'), findsOneWidget);
    expect(find.text('Dismiss'), findsOneWidget);
  });

  test('reminder scheduling refuses past times and reports via debugSink',
      () async {
    final events = <String>[];
    FieldNotesNotifications.debugSink = (t, b) => events.add(t);
    addTearDown(() => FieldNotesNotifications.debugSink = null);
    final n = FieldNotesNotifications();
    expect(
      await n.scheduleNoteReminder(
          42, 'Bought cotton seeds', DateTime.now().subtract(const Duration(minutes: 1))),
      isFalse,
    );
    expect(events, isEmpty);
    expect(
      await n.scheduleNoteReminder(
          42, 'Bought cotton seeds', DateTime.now().add(const Duration(hours: 1))),
      isTrue,
    );
    expect(events, ['Reminder set']);
    await n.cancelNoteReminder(42);
    expect(events, ['Reminder set', 'Reminder cancelled']);
  });

  test('failure notification is captured by debugSink', () async {
    final events = <String>[];
    FieldNotesNotifications.debugSink = (t, b) => events.add('$t|$b');
    addTearDown(() => FieldNotesNotifications.debugSink = null);
    final n = FieldNotesNotifications();
    await n.notifyTranscriptionFailed('Bought cotton seeds');
    expect(events.single, startsWith('Transcription failed|Bought cotton seeds'));
    expect(events.single, contains('check the recording'));
  });

  testWidgets('review screen offers reminder and wires set + cancel',
      (tester) async {
    DateTime? scheduled;
    var cleared = 0;
    final note = _note();
    await tester.pumpWidget(_app(ReviewScreen(
      note: note,
      canTranscribe: false,
      onSaved: () async {},
      debugDisablePlayback: true,
      onSetReminder: (when) async {
        scheduled = when;
        note.reminderAt = when;
        return true;
      },
      onClearReminder: () async {
        cleared++;
        note.reminderAt = null;
      },
    )));
    await tester.pumpAndSettle();

    await tester.scrollUntilVisible(
      find.text('Remind me about this note'),
      80,
      scrollable: find.byWidgetPredicate((w) => w is Scrollable && w.restorationId != 'editable'),
    );
    await tester.ensureVisible(find.text('Remind me about this note'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Remind me about this note')); 
    await tester.pumpAndSettle();
    await tester.tap(find.text('In 1 hour'));
    await tester.pumpAndSettle();
    expect(scheduled, isNotNull);
    expect(scheduled!.isAfter(DateTime.now()), isTrue);
    expect(note.reminderAt, scheduled);
    // The card shows the set time; the snackbar repeats it.
    expect(find.textContaining('Reminder set for'), findsNWidgets(2));

    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(cleared, 1);
    expect(note.reminderAt, isNull);
    expect(find.text('Remind me about this note'), findsOneWidget);
  });

  testWidgets('note reminder round-trips through JSON', (tester) async {
    final note = _note();
    final when = DateTime(2026, 11, 14, 9);
    note.reminderAt = when;
    final back = Note.fromJson(note.toJson());
    expect(back.reminderAt, when);
    expect(_note().reminderAt, isNull);
    expect(Note.fromJson(_note().toJson()).reminderAt, isNull);
  });
}
