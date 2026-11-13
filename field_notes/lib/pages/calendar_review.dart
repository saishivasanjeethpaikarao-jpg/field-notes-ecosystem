import 'package:flutter/material.dart';

import '../google_calendar.dart';

/// No network work: a returned event is explicit approval for this payload.
Future<NoteCalendarEvent?> reviewCalendarEvent(
  BuildContext context,
  NoteCalendarEvent original, {
  required String email,
}) => showDialog<NoteCalendarEvent>(
  context: context,
  builder: (_) => CalendarReviewDialog(original: original, email: email),
);

class CalendarReviewDialog extends StatefulWidget {
  const CalendarReviewDialog({
    super.key,
    required this.original,
    required this.email,
  });
  final NoteCalendarEvent original;
  final String email;
  @override
  State<CalendarReviewDialog> createState() => _CalendarReviewDialogState();
}

class _CalendarReviewDialogState extends State<CalendarReviewDialog> {
  late final title = TextEditingController(text: widget.original.title);
  late final details = TextEditingController(text: widget.original.description);
  late DateTime start = widget.original.start;
  late DateTime end = widget.original.end.isAfter(start)
      ? widget.original.end
      : start.add(const Duration(minutes: 1));
  @override
  void dispose() {
    title.dispose();
    details.dispose();
    super.dispose();
  }

  Future<DateTime?> choose(DateTime value) async {
    final date = await showDatePicker(
      context: context,
      initialDate: value,
      firstDate: DateTime(2000),
      lastDate: DateTime(2100),
    );
    if (date == null || !mounted) return null;
    final time = await showTimePicker(
      context: context,
      initialTime: TimeOfDay.fromDateTime(value),
    );
    if (time == null || !mounted) return null;
    return DateTime(date.year, date.month, date.day, time.hour, time.minute);
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('Review Calendar event'),
    content: SizedBox(
      width: 420,
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'Save to the Field Notes calendar for ${widget.email}. This sends only the text and times below, not audio.',
            ),
            const SizedBox(height: 16),
            TextField(
              controller: title,
              onChanged: (_) => setState(() {}),
              decoration: const InputDecoration(labelText: 'Event title'),
            ),
            TextField(
              controller: details,
              maxLines: 4,
              decoration: const InputDecoration(labelText: 'Event details'),
            ),
            TextButton(
              onPressed: () async {
                final v = await choose(start);
                if (v != null && mounted) setState(() => start = v);
              },
              child: Text(
                'Starts: ${start.toString().substring(0, 16)} (UTC${start.timeZoneOffset.isNegative ? '-' : '+'}${start.timeZoneOffset.inHours.abs().toString().padLeft(2, '0')}:${(start.timeZoneOffset.inMinutes.abs() % 60).toString().padLeft(2, '0')})',
              ),
            ),
            TextButton(
              onPressed: () async {
                final v = await choose(end);
                if (v != null && mounted) setState(() => end = v);
              },
              child: Text(
                'Ends: ${end.toString().substring(0, 16)} (UTC${end.timeZoneOffset.isNegative ? '-' : '+'}${end.timeZoneOffset.inHours.abs().toString().padLeft(2, '0')}:${(end.timeZoneOffset.inMinutes.abs() % 60).toString().padLeft(2, '0')})',
              ),
            ),
            if (!end.isAfter(start)) const Text('End must be after start.'),
          ],
        ),
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('Cancel'),
      ),
      FilledButton(
        onPressed: !end.isAfter(start) || title.text.trim().isEmpty
            ? null
            : () {
                if (title.text.trim().isEmpty) return;
                Navigator.pop(
                  context,
                  NoteCalendarEvent(
                    title: title.text.trim(),
                    description: details.text,
                    start: start,
                    end: end,
                  ),
                );
              },
        child: const Text('Save to Google Calendar'),
      ),
    ],
  );
}
