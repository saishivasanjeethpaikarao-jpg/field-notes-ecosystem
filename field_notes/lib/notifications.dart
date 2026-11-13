import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:timezone/data/latest_all.dart' as tz_data;
import 'package:timezone/timezone.dart' as tz;

/// Local notifications the app actually sends: "transcript ready" when a
/// queued/background cloud transcription finishes, and "transcription
/// failed" when a background attempt fails (the recording always stays on
/// the phone). The recording-in-progress notification is owned by the
/// foreground service, not this class.
///
/// Tests never touch the plugin: [debugSink] captures notifications instead.
class FieldNotesNotifications {
  FieldNotesNotifications();

  final _plugin = FlutterLocalNotificationsPlugin();
  bool _initialized = false;

  /// Test seam: when set, notifications go here instead of the plugin.
  static void Function(String title, String body)? debugSink;

  static const _channel = NotificationDetails(
    android: AndroidNotificationDetails(
      'field_notes_results',
      'Field Notes results',
      channelDescription: 'A transcript is ready to review.',
      importance: Importance.defaultImportance,
    ),
  );

  Future<void> init() async {
    if (_initialized || debugSink != null) {
      _initialized = true;
      return;
    }
    try {
      await _plugin.initialize(
        const InitializationSettings(
          android: AndroidInitializationSettings('@mipmap/ic_launcher'),
        ),
      );
    } catch (_) {
      // Notifications are nice-to-have; the app must work without them.
    }
    _initialized = true;
  }

  Future<void> notifyTranscriptReady(String noteTitle) {
    if (debugSink != null) {
      debugSink!('Transcript ready', '$noteTitle - tap to review it.');
      return Future.value();
    }
    if (!_initialized) return Future.value();
    return _plugin.show(
      1001,
      'Transcript ready',
      '$noteTitle - tap to review it.',
      _channel,
    );
  }

  /// Schedules a user-set reminder for one note at [when]. Uses inexact
  /// alarms on purpose: the app has no exact-alarm permission, so a
  /// reminder can arrive a few minutes late under battery saving. The UI
  /// says 'reminder', never a precise-alarm promise.
  ///
  /// [when] must be in the future; past times are refused with false.
  Future<bool> scheduleNoteReminder(
    int notificationId,
    String noteTitle,
    DateTime when,
  ) {
    if (!when.isAfter(DateTime.now())) return Future.value(false);
    if (debugSink != null) {
      debugSink!('Reminder set', '$noteTitle - ${_formatWhen(when)}');
      return Future.value(true);
    }
    if (!_initialized) return Future.value(false);
    _ensureTz();
    // India has no DST, so a fixed-offset local location built from the
    // device's current offset is correct there; elsewhere a reminder set
    // across a DST change can be off by the offset delta.
    final scheduled = tz.TZDateTime.from(when, tz.local);
    return _plugin
        .zonedSchedule(
          notificationId,
          'Note reminder',
          noteTitle,
          scheduled,
          _channel,
          uiLocalNotificationDateInterpretation:
              UILocalNotificationDateInterpretation.absoluteTime,
          androidScheduleMode: AndroidScheduleMode.inexactAllowWhileIdle,
        )
        .then((_) => true)
        .catchError((_) => false);
  }

  /// Said once at launch for a reminder whose time already passed.
  Future<void> notifyMissedReminder(int id, String noteTitle, DateTime was) {
    final body = '$noteTitle - was due ${_formatWhen(was)}. Open the note.';
    if (debugSink != null) {
      debugSink!('Missed reminder', body);
      return Future.value();
    }
    if (!_initialized) return Future.value();
    return _plugin.show(id, 'Missed reminder', body, _channel);
  }

  Future<void> cancelNoteReminder(int notificationId) {
    if (debugSink != null) {
      debugSink!('Reminder cancelled', '');
      return Future.value();
    }
    if (!_initialized) return Future.value();
    return _plugin.cancel(notificationId);
  }

  static bool _tzReady = false;
  static void _ensureTz() {
    if (_tzReady) return;
    tz_data.initializeTimeZones();
    final off = DateTime.now().timeZoneOffset;
    tz.setLocalLocation(
      tz.Location('device', [off.inMilliseconds], [0], [
        tz.TimeZone(off.inMilliseconds, isDst: false, abbreviation: 'LOC'),
      ]),
    );
    _tzReady = true;
  }

  static String _formatWhen(DateTime w) =>
      '${w.day}/${w.month} ${w.hour.toString().padLeft(2, '0')}:${w.minute.toString().padLeft(2, '0')}';

  Future<void> notifyTranscriptionFailed(String noteTitle) {
    // No claim about the audio's state: nothing here has verified the
    // file, so the message points at checking it instead.
    const body = 'Open the note to check the recording and retry.';
    if (debugSink != null) {
      debugSink!('Transcription failed', '$noteTitle - $body');
      return Future.value();
    }
    if (!_initialized) return Future.value();
    return _plugin.show(
      1002,
      'Transcription failed',
      '$noteTitle - $body',
      _channel,
    );
  }
}
