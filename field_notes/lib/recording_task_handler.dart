import 'package:flutter_foreground_task/flutter_foreground_task.dart';

/// Notification button id for stopping an in-progress recording from the
/// lock-screen / notification shade.
const kStopRecordingButtonId = 'stop_recording';

/// Entry point for the recording foreground service isolate. The recorder
/// itself lives in the main isolate; this handler only forwards the Stop
/// button press there, so the stop goes through the same guarded path as
/// the in-app button (never a second, unguarded stop).
@pragma('vm:entry-point')
void recordingTaskCallback() {
  FlutterForegroundTask.setTaskHandler(RecordingTaskHandler());
}

class RecordingTaskHandler extends TaskHandler {
  @override
  Future<void> onStart(DateTime timestamp, TaskStarter starter) async {}

  @override
  void onRepeatEvent(DateTime timestamp) {}

  @override
  Future<void> onDestroy(DateTime timestamp, bool isTimeout) async {}

  @override
  void onNotificationButtonPressed(String id) {
    if (id == kStopRecordingButtonId) {
      FlutterForegroundTask.sendDataToMain(kStopRecordingButtonId);
    }
  }
}
