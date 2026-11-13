import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:googleapis/calendar/v3.dart' as cal;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:field_notes/google_calendar.dart';

void main() {
  test('narrow scope never lists calendars and account IDs keep separate destinations', () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final paths = <String>[];
    final specStart = DateTime(2026), specEnd = DateTime(2026, 1, 1, 1);
    var creates = 0;
    final eventIds = <String>[];
    final client = MockClient((r) async {
      paths.add(r.url.path);
      if (r.url.path.endsWith('/calendars')) {
        creates++;
        return http.Response(
          jsonEncode({'id': 'synthetic-calendar-$creates'}),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      if (r.url.path.endsWith('/events')) {
        final body = jsonDecode(r.body);
        expect(body['summary'], 'Reviewed title');
        expect(body['description'], 'Synthetic');
        expect(body['start']['dateTime'], specStart.toUtc().toIso8601String());
        expect(body['end']['dateTime'], specEnd.toUtc().toIso8601String());
        eventIds.add(body['id']);
        expect(body['id'], matches(RegExp(r'^[a-v0-9]{5,1024}$')));
        return http.Response(
          '{"id":"synthetic-event"}',
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      throw StateError('Unexpected endpoint ${r.url}');
    });
    final spec = NoteCalendarEvent(
      title: 'Reviewed title',
      description: 'Synthetic',
      start: DateTime(2026),
      end: DateTime(2026, 1, 1, 1),
    );
    final api = cal.CalendarApi(client);
    await saveReviewedCalendarEvent(
      api,
      prefs,
      'google-id-one',
      spec,
      noteId: 'synthetic-note',
    );
    await saveReviewedCalendarEvent(
      api,
      prefs,
      'google-id-one',
      spec,
      noteId: 'synthetic-note',
    );
    expect(creates, 1);
    expect(eventIds[0], eventIds[1]);
    await saveReviewedCalendarEvent(
      api,
      prefs,
      'google-id-two',
      spec,
      noteId: 'synthetic-note',
    );
    expect(creates, 2);
    expect(paths.any((p) => p.contains('calendarList')), isFalse);
    expect(
      paths.where((p) => p.contains('synthetic-calendar-1/events')).length,
      2,
    );
    await expectLater(
      saveReviewedCalendarEvent(
        api,
        prefs,
        'google-id-one',
        NoteCalendarEvent(
          title: '',
          description: 'Synthetic',
          start: specStart,
          end: specEnd,
        ),
        noteId: 'synthetic-note',
      ),
      throwsArgumentError,
    );
    client.close();
  });
}
