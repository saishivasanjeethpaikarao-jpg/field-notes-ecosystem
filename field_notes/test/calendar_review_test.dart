import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:field_notes/google_calendar.dart';
import 'package:field_notes/pages/calendar_review.dart';

void main() {
  final event = NoteCalendarEvent(
    title: 'Synthetic visit',
    description: 'Synthetic details, no audio',
    start: DateTime(2026, 11, 13, 10),
    end: DateTime(2026, 11, 13, 11),
  );
  testWidgets('cancel sends no payload; save returns reviewed edits only', (
    t,
  ) async {
    NoteCalendarEvent? result;
    await t.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (c) => Scaffold(
            body: TextButton(
              onPressed: () async {
                result = await reviewCalendarEvent(
                  c,
                  event,
                  email: 'sample@example.invalid',
                );
              },
              child: const Text('Open'),
            ),
          ),
        ),
      ),
    );
    await t.tap(find.text('Open'));
    await t.pumpAndSettle();
    expect(find.textContaining('not audio'), findsOneWidget);
    await t.tap(find.text('Cancel'));
    await t.pumpAndSettle();
    expect(result, isNull);
    await t.tap(find.text('Open'));
    await t.pumpAndSettle();
    await t.enterText(find.byType(TextField).first, 'Reviewed title');
    await t.tap(find.text('Save to Google Calendar'));
    await t.pumpAndSettle();
    expect(result!.title, 'Reviewed title');
    expect(result!.description, event.description);
    expect(result!.start, event.start);
  });
}
