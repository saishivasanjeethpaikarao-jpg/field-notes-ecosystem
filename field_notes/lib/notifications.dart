import 'package:flutter_local_notifications/flutter_local_notifications.dart';

/// Local notifications the app actually sends. Today: one event -
/// "transcript ready" when a queued/background cloud transcription finishes
/// and the user was not watching the screen. The recording-in-progress
/// notification is owned by the foreground service, not this class.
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
}
