/// Finds date mentions in a transcript and turns them into suggestions the
/// user can approve into Google Calendar. A mentioned date is not always an
/// appointment, so nothing here is auto-created: every suggestion is shown
/// with the sentence it came from, and the user confirms in Google Calendar
/// itself. Times are only attached when a time was actually spoken - no
/// invented times; a date without a time becomes an all-day suggestion.
library;

class DateSuggestion {
  /// Resolved local date/time. When [hasTime] is false, only the date part
  /// is meaningful and the suggestion must be treated as all-day.
  final DateTime date;
  final bool hasTime;

  /// True when the sentence frames the date as a deadline ("before Friday",
  /// "by 12 Nov") rather than something happening on that date. Deadlines
  /// are labeled as such - the app never decides it is an appointment.
  final bool isDeadline;

  /// The sentence the date was found in, so the user can judge it.
  final String snippet;

  const DateSuggestion({
    required this.date,
    required this.hasTime,
    this.isDeadline = false,
    required this.snippet,
  });
}

const _weekdays = {
  'monday': DateTime.monday,
  'mon': DateTime.monday,
  'tuesday': DateTime.tuesday,
  'tue': DateTime.tuesday,
  'tues': DateTime.tuesday,
  'wednesday': DateTime.wednesday,
  'wed': DateTime.wednesday,
  'thursday': DateTime.thursday,
  'thu': DateTime.thursday,
  'thur': DateTime.thursday,
  'thurs': DateTime.thursday,
  'friday': DateTime.friday,
  'fri': DateTime.friday,
  'saturday': DateTime.saturday,
  'sat': DateTime.saturday,
  'sunday': DateTime.sunday,
  'sun': DateTime.sunday,
};

const _months = {
  'jan': 1,
  'january': 1,
  'feb': 2,
  'february': 2,
  'mar': 3,
  'march': 3,
  'apr': 4,
  'april': 4,
  'may': 5,
  'jun': 6,
  'june': 6,
  'jul': 7,
  'july': 7,
  'aug': 8,
  'august': 8,
  'sep': 9,
  'sept': 9,
  'september': 9,
  'oct': 10,
  'october': 10,
  'nov': 11,
  'november': 11,
  'dec': 12,
  'december': 12,
};

DateTime _dateOnly(DateTime d) => DateTime(d.year, d.month, d.day);

/// Scans [text] sentence by sentence for date mentions, resolving them
/// against [recordedAt] (the recording's own local time, so "Friday" means
/// the Friday the speaker meant at recording time). Returns at most one
/// suggestion per distinct resolved date+time.
List<DateSuggestion> findDateSuggestions(String text, DateTime recordedAt) {
  final base = _dateOnly(recordedAt);
  final sentences = text
      .split(RegExp(r'[.!?\n]+'))
      .map((s) => s.trim())
      .where((s) => s.length >= 8)
      .toList();
  final out = <DateSuggestion>[];
  final seen = <String>{};

  void add(
    DateTime date,
    bool hasTime,
    String snippet, {
    bool isDeadline = false,
  }) {
    final key = '${date.toIso8601String()}|$hasTime|$isDeadline';
    if (seen.contains(key)) return;
    seen.add(key);
    out.add(
      DateSuggestion(
        date: date,
        hasTime: hasTime,
        isDeadline: isDeadline,
        snippet: snippet,
      ),
    );
  }

  for (var sentence in sentences) {
    final lower = sentence.toLowerCase();
    DateTime? day;

    // Relative day words.
    if (RegExp(r'\bday after tomorrow\b').hasMatch(lower)) {
      day = base.add(const Duration(days: 2));
    } else if (RegExp(r'\btomorrow\b').hasMatch(lower)) {
      day = base.add(const Duration(days: 1));
    } else if (RegExp(r'\btoday\b').hasMatch(lower)) {
      day = base;
    }

    // "next Friday" / "this Friday" / bare "Friday".
    if (day == null) {
      final nextM = RegExp(r'\bnext\s+([a-z]+)\b').firstMatch(lower);
      final thisM = RegExp(r'\bthis\s+([a-z]+)\b').firstMatch(lower);
      if (nextM != null && _weekdays.containsKey(nextM.group(1))) {
        final target = _weekdays[nextM.group(1)]!;
        var delta = (target - base.weekday) % 7;
        if (delta == 0) delta = 7;
        day = base.add(Duration(days: delta + 7));
      } else if (thisM != null && _weekdays.containsKey(thisM.group(1))) {
        final target = _weekdays[thisM.group(1)]!;
        var delta = (target - base.weekday) % 7;
        day = base.add(Duration(days: delta)); // can be today
      } else {
        for (final entry in _weekdays.entries) {
          if (RegExp('\\b${entry.key}\\b').hasMatch(lower)) {
            // Bare weekday: nearest upcoming occurrence; said on the same
            // weekday it means today.
            var delta = (entry.value - base.weekday) % 7;
            day = base.add(Duration(days: delta));
            break;
          }
        }
      }
    }

    // Explicit dates: "12 Nov", "Nov 12", "12 November 2026", "12/11", "12-11-26".
    if (day == null) {
      final monthNames = _months.keys.join('|');
      var m = RegExp(
        '\\b(\\d{1,2})(?:st|nd|rd|th)?\\s+($monthNames)\\b(?:\\s+(\\d{4}))?',
      ).firstMatch(lower);
      if (m == null) {
        m = RegExp(
          '\\b($monthNames)\\s+(\\d{1,2})(?:st|nd|rd|th)?\\b(?:\\s*,?\\s*(\\d{4}))?',
        ).firstMatch(lower);
        if (m != null) {
          final mon = _months[m.group(1)]!;
          final d = int.parse(m.group(2)!);
          final y = m.group(3) != null ? int.parse(m.group(3)!) : null;
          day = _resolveExplicit(base, y, mon, d);
        }
      } else {
        final d = int.parse(m.group(1)!);
        final mon = _months[m.group(2)]!;
        final y = m.group(3) != null ? int.parse(m.group(3)!) : null;
        day = _resolveExplicit(base, y, mon, d);
      }
    }
    if (day == null) {
      final numeric = RegExp(r'\b(\d{1,2})[/-](\d{1,2})(?:[/-](\d{2,4}))?\b')
          .firstMatch(lower);
      if (numeric != null) {
        // Convention here is day-first (Indian usage).
        final d = int.parse(numeric.group(1)!);
        final mon = int.parse(numeric.group(2)!);
        if (mon >= 1 && mon <= 12 && d >= 1 && d <= 31) {
          var y = numeric.group(3) != null
              ? int.parse(numeric.group(3)!)
              : null;
          if (y != null && y < 100) y += 2000;
          day = _resolveExplicit(base, y, mon, d);
        }
      }
    }

    if (day == null) continue;

    // A time only counts when one was actually spoken: "at 5 pm", "5:30",
    // "17:30", "10am". Otherwise the suggestion stays all-day.
    DateTime result = day;
    var hasTime = false;
    final t = RegExp(r'\b(?:at\s+)?(\d{1,2})(?::(\d{2}))?\s*(am|pm)\b')
        .firstMatch(lower);
    final t24 = RegExp(r'\b([01]?\d|2[0-3]):([0-5]\d)\b').firstMatch(lower);
    if (t != null) {
      var h = int.parse(t.group(1)!);
      final min = t.group(2) != null ? int.parse(t.group(2)!) : 0;
      final ap = t.group(3)!;
      if (h >= 1 && h <= 12) {
        if (ap == 'pm' && h != 12) h += 12;
        if (ap == 'am' && h == 12) h = 0;
        result = DateTime(day.year, day.month, day.day, h, min);
        hasTime = true;
      }
    } else if (t24 != null) {
      result = DateTime(
        day.year,
        day.month,
        day.day,
        int.parse(t24.group(1)!),
        int.parse(t24.group(2)!),
      );
      hasTime = true;
    }
    // "before Friday", "by 12 Nov", "until Monday" frame the date as a
    // deadline, not as the time of an event.
    final isDeadline = RegExp(r'\b(before|by|until|till)\b').hasMatch(lower);
    add(
      result,
      hasTime,
      sentence.length > 140 ? '${sentence.substring(0, 140)}...' : sentence,
      isDeadline: isDeadline,
    );
  }
  out.sort((a, b) => a.date.compareTo(b.date));
  return out;
}

/// Explicit calendar date without a spoken year picks the nearest sensible
/// year: the recording's year, rolling forward a year when the date is
/// already past (a farmer in November means next January, not last one).
DateTime? _resolveExplicit(DateTime base, int? year, int month, int day) {
  if (month < 1 || month > 12 || day < 1 || day > 31) return null;
  if (year != null) return DateTime(year, month, day);
  var candidate = DateTime(base.year, month, day);
  if (candidate.isBefore(base)) {
    candidate = DateTime(base.year + 1, month, day);
  }
  return candidate;
}

/// Builds the Google Calendar "create event" web link for a suggestion the
/// user tapped. Google Calendar itself shows the confirmation screen - the
/// app never writes to the calendar directly.
Uri calendarTemplateUrl(DateSuggestion s, String noteTitle) {
  String two(int v) => v.toString().padLeft(2, '0');
  final String dates;
  if (s.hasTime) {
    final start = s.date;
    final end = start.add(const Duration(hours: 1));
    String f(DateTime d) =>
        '${d.year}${two(d.month)}${two(d.day)}T${two(d.hour)}${two(d.minute)}00';
    dates = '${f(start)}/${f(end)}';
  } else {
    final d = _dateOnly(s.date);
    final next = d.add(const Duration(days: 1));
    String f(DateTime x) => '${x.year}${two(x.month)}${two(x.day)}';
    dates = '${f(d)}/${f(next)}'; // all-day, no invented time
  }
  return Uri.https('calendar.google.com', '/calendar/render', {
    'action': 'TEMPLATE',
    'text': noteTitle,
    'dates': dates,
    'details': 'Mentioned in a Field Notes recording: "${s.snippet}"',
  });
}
