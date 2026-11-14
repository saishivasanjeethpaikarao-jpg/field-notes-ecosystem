import 'package:flutter_foreground_task/flutter_foreground_task.dart';

import 'recording_task_handler.dart';

/// A request result is not proof of a running service. Both must agree.
Future<bool> startRecordingService({
  Future<ServiceRequestResult> Function()? start,
  Future<bool> Function()? running,
}) async {
  try {
    final result =
        await (start?.call() ??
            FlutterForegroundTask.startService(
              serviceTypes: const [ForegroundServiceTypes.microphone],
              notificationTitle: 'Field Notes is recording',
              notificationText:
                  'Tap to return. Stop & save keeps your audio on this phone.',
              notificationButtons: const [
                NotificationButton(
                  id: kStopRecordingButtonId,
                  text: 'Stop & save',
                ),
              ],
              callback: recordingTaskCallback,
            ));
    return result is ServiceRequestSuccess &&
        await (running?.call() ?? FlutterForegroundTask.isRunningService);
  } catch (_) {
    return false;
  }
}
