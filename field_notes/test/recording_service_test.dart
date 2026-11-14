import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:field_notes/recording_service.dart';
import 'package:field_notes/recording_task_handler.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('service failure object is not pocket recording success', () async {
    var reads = 0;
    expect(
      await startRecordingService(
        start: () async =>
            ServiceRequestFailure(error: StateError('OS denied')),
        running: () async {
          reads++;
          return true;
        },
      ),
      isFalse,
    );
    expect(reads, 0);
    expect(
      await startRecordingService(
        start: () async => const ServiceRequestSuccess(),
        running: () async => false,
      ),
      isFalse,
    );
    expect(
      await startRecordingService(
        start: () async => const ServiceRequestSuccess(),
        running: () async => true,
      ),
      isTrue,
    );
  });
  test('recording notification Stop crosses initialized port once', () async {
    FlutterForegroundTask.initCommunicationPort();
    final data = <Object>[];
    void received(Object value) => data.add(value);
    FlutterForegroundTask.addTaskDataCallback(received);
    try {
      final handler = RecordingTaskHandler();
      handler.onNotificationButtonPressed('other');
      handler.onNotificationButtonPressed(kStopRecordingButtonId);
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(data, [kStopRecordingButtonId]);
    } finally {
      FlutterForegroundTask.removeTaskDataCallback(received);
    }
  });
}
