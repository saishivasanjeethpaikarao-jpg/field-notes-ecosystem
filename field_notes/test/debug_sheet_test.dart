import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:field_notes/main.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  testWidgets('debug sheet open', (WidgetTester tester) async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('com.llfbandit.record/messages'),
      (call) async => null,
    );
    tester.view.physicalSize = const Size(1080, 2400);
    tester.view.devicePixelRatio = 3.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(const MaterialApp(home: NotesHomePage(debugNotes: [])));
    await tester.pumpAndSettle();
    debugPrint('icons: ${find.byIcon(Icons.settings_outlined).evaluate().length}');
    await tester.tap(find.byIcon(Icons.settings_outlined));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    debugPrint('Transcription found: ${find.text('Transcription').evaluate().length}');
  });
}