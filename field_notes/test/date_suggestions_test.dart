import 'package:field_notes/date_suggestions.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  // Wednesday 11 Nov 2026, 5:44 PM local - the shape of a real field note.
  final recordedAt = DateTime(2026, 11, 11, 17, 44);

  group('findDateSuggestions', () {
    test('no date mentioned means no suggestions', () {
      expect(
          findDateSuggestions(
              'The crop looks fine and irrigation is okay.', recordedAt),
          isEmpty);
    });

    test('"spray before Friday" resolves to the coming Friday', () {
      final s = findDateSuggestions(
          'We should spray before Friday and check irrigation.', recordedAt);
      expect(s.length, 1);
      expect(s.first.date, DateTime(2026, 11, 13)); // Fri 13 Nov 2026
      expect(s.first.hasTime, isFalse); // no time was spoken - stays all-day
      expect(s.first.snippet, contains('spray before Friday'));
    });

    test('tomorrow and day after tomorrow resolve from recording time', () {
      final s = findDateSuggestions(
          'Call the dealer tomorrow. The picker comes day after tomorrow.',
          recordedAt);
      expect(s.map((e) => e.date),
          containsAll([DateTime(2026, 11, 12), DateTime(2026, 11, 13)]));
    });

    test('explicit date without a year rolls forward, never backward', () {
      final s = findDateSuggestions(
          'The soil sample results come on 5 January.', recordedAt);
      expect(s.length, 1);
      expect(s.first.date, DateTime(2027, 1, 5)); // not Jan 2026, already past
    });

    test('numeric dates are day-first', () {
      final s = findDateSuggestions('Payment due 5/12.', recordedAt);
      expect(s.length, 1);
      expect(s.first.date, DateTime(2026, 12, 5));
    });

    test('a spoken clock time is kept; nothing is invented', () {
      final s = findDateSuggestions(
          'Meet the buyer tomorrow at 5 pm.', recordedAt);
      expect(s.length, 1);
      expect(s.first.hasTime, isTrue);
      expect(s.first.date, DateTime(2026, 11, 12, 17, 0));
    });

    test('the same date in two sentences appears once', () {
      final s = findDateSuggestions(
          'Spray on Friday. Friday is also good for the second dose.',
          recordedAt);
      expect(s.length, 1);
    });

    test('short fragments are ignored', () {
      expect(findDateSuggestions('Fri. ok.', recordedAt), isEmpty);
    });
  });

  group('calendarTemplateUrl', () {
    test('all-day suggestion uses date-only range, never an invented time', () {
      final s = DateSuggestion(
          date: DateTime(2026, 11, 13), hasTime: false, snippet: 'x');
      final url = calendarTemplateUrl(s, 'Field visit');
      expect(url.toString(), contains('dates=20261113%2F20261114'));
      expect(url.toString(), isNot(contains('T000000')));
    });

    test('timed suggestion carries a one-hour window', () {
      final s = DateSuggestion(
          date: DateTime(2026, 11, 12, 17, 0), hasTime: true, snippet: 'x');
      final url = calendarTemplateUrl(s, 'Field visit');
      expect(url.toString(),
          contains('dates=20261112T170000%2F20261112T180000'));
    });
  });
}
