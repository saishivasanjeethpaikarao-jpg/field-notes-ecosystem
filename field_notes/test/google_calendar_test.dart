import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:field_notes/google_calendar.dart';
import 'package:field_notes/note.dart';
import 'package:field_notes/review_screen.dart';
import 'package:field_notes/pages/settings_page.dart';

Note _note() => Note(
      id: 'g1',
      createdAt: DateTime(2026, 11, 10, 9, 30),
      type: 'Field Visit',
      audioPath: '/tmp/nope.wav',
      durationSec: 198,
      summary: 'Bought cotton seeds',
      details: 'Also ordered 2 bags of urea',
    );

void main() {
  test('scope is the dedicated app-created calendar scope', () {
    expect(kGoogleCalendarScope, endsWith('calendar.app.created'));
    expect(kGoogleCalendarScope, isNot(contains('calendar.readonly')));
  });

  test('event build excludes unverified summary and keeps details and recording window', () {
    final spec = NoteCalendarEvent.build(_note());
    expect(spec.title, 'Field visit - 10/11');
    expect(spec.title, isNot(contains('Bought cotton seeds')));
    expect(spec.description, contains('2 bags of urea'));
    expect(spec.start, DateTime(2026, 11, 10, 9, 30));
    expect(spec.end, DateTime(2026, 11, 10, 9, 30).add(const Duration(seconds: 198)));
  });

  test('event build falls back to a dated title without a summary', () {
    final n = _note()..summary = '';
    expect(NoteCalendarEvent.build(n).title, 'Field visit - 10/11');
  });

  test('addEventFor without a connection fails honestly', () async {
    final connector = GoogleCalendarConnector();
    final result = await connector.addEventFor(_note());
    expect(result.succeeded, isFalse);
    expect(result.error, contains('not connected'));
  });

  testWidgets('review screen shows Log this visit in Calendar and reports failure',
      (tester) async {
    var calls = 0;
    await tester.pumpWidget(MaterialApp(
      home: ReviewScreen(
        note: _note(),
        canTranscribe: false,
        onSaved: () async {},
        debugDisablePlayback: true,
        onAddToCalendar: () async {
          calls++;
          return false; // no calendar app answered
        },
      ),
    ));
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
      find.text('Log this visit in Calendar'),
      80,
      scrollable: find.byWidgetPredicate((w) => w is Scrollable && w.restorationId != 'editable'),
    );
    await tester.ensureVisible(find.text('Log this visit in Calendar'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Log this visit in Calendar')); 
    await tester.pumpAndSettle();
    expect(calls, 1);
    expect(find.textContaining('No calendar app answered'), findsOneWidget);
  });

  testWidgets('settings hides the Calendar group without the config gate',
      (tester) async {
    await tester.pumpWidget(const MaterialApp(
      home: SettingsPage(
        providerId: 'none',
        modelInstalled: {},
        downloadingModelId: null,
        downloadProgress: null,
        onSetProvider: _noopProvider,
        onDownloadModel: _noopModel,
      ),
    ));
    await tester.pumpAndSettle();
    expect(find.text('Google Calendar'), findsNothing);
  });

  testWidgets('settings shows connect state behind the config gate',
      (tester) async {
    var connected = 0;
    await tester.pumpWidget(MaterialApp(
      home: SettingsPage(
        providerId: 'none',
        modelInstalled: const {},
        downloadingModelId: null,
        downloadProgress: null,
        onSetProvider: _noopProvider,
        onDownloadModel: _noopModel,
        googleConfigured: true,
        googleEmail: '',
        onGoogleConnect: () async {
          connected++;
        },
      ),
    ));
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
      find.text('Google Calendar'),
      80,
      scrollable: find.byWidgetPredicate((w) => w is Scrollable && w.restorationId != 'editable'),
    );
    expect(find.text('Not connected'), findsOneWidget);
    await tester.tap(find.text('Connect'));
    await tester.pumpAndSettle();
    expect(connected, 1);
  });
}

void _noopProvider(String _) {}
void _noopModel(dynamic _) {}
