import 'dart:io';

import 'package:field_notes/device_connection.dart';
import 'package:field_notes/main.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final secure = <String, String>{};
  testWidgets(
    'typed label with keyboard inset then agree: dialog closes cleanly and request is pending',
    (t) async {
      final dir = Directory.systemTemp.createTempSync('fn_repro');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            const MethodChannel('com.llfbandit.record/messages'),
            (c) async => null,
          );
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
            (c) async {
              final a = c.arguments as Map;
              if (c.method == 'read') return secure[a['key']];
              if (c.method == 'write') {
                secure[a['key'] as String] = a['value'] as String;
              }
              return null;
            },
          );
      WidgetController.hitTestWarningShouldBeFatal = true;
      addTearDown(() {
        WidgetController.hitTestWarningShouldBeFatal = false;
        DeviceConnection.debugRequest = null;
        t.view.resetViewInsets();
        dir.deleteSync(recursive: true);
      });
      DeviceConnection.debugRequest = (a, p, l) async {
        expect(a, 'request');
        expect(l, 'Dad field phone');
        return 'pending';
      };
      await t.pumpWidget(
        MaterialApp(
          home: NotesHomePage(debugNotes: [], debugDirectory: dir),
        ),
      );
      await t.pumpAndSettle();
      await t.tap(find.text('Settings'));
      await t.pumpAndSettle();
      await t.tap(find.byIcon(Icons.graphic_eq));
      await t.pumpAndSettle();
      await t.runAsync(() => t.tap(find.text('Connect cloud transcription')));
      await t.pumpAndSettle();
      final editable = find.byType(EditableText);
      await t.ensureVisible(editable);
      await t.pumpAndSettle();
      await t.tap(editable);
      await t.pump();
      expect(t.widget<EditableText>(editable).focusNode.hasFocus, isTrue);
      await t.pump();
      await t.enterText(find.byType(TextField), 'Dad field phone');
      t.view.viewInsets = const FakeViewPadding(bottom: 800);
      await t.pump(const Duration(milliseconds: 300));
      await t.tap(find.text('Agree and request access'));
      t.view.resetViewInsets();
      for (var i = 0; i < 20; i++) {
        await t.pump(const Duration(milliseconds: 50));
      }
      await t.runAsync(() => Future.delayed(const Duration(milliseconds: 100)));
      await t.pumpAndSettle();
      expect(
        find.textContaining('Family access is not connected yet'),
        findsOneWidget,
      );
    },
  );
}
