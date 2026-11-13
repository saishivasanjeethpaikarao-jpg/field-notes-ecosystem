import 'dart:io';
import 'dart:convert';
import 'dart:ui' as ui;

import 'package:crypto/crypto.dart';
import 'package:flutter/rendering.dart';
import 'package:field_notes/google_calendar.dart';

import 'package:field_notes/device_connection.dart';
import 'package:field_notes/main.dart';
import 'package:field_notes/cloud_transcription.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

part 'family_identity_cases.dart';

void main() {
  group('Family identity', familyIdentityTests);
  TestWidgetsFlutterBinding.ensureInitialized();
  final secure = <String, String>{};
  late Directory dir;
  setUp(() {
    dir = Directory.systemTemp.createTempSync('fn_connect');
    secure.clear();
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
            if (c.method == 'write')
              secure[a['key'] as String] = a['value'] as String;
            if (c.method == 'delete') secure.remove(a['key']);
            return null;
          },
        );
  });
  tearDown(() {
    DeviceConnection.debugRequest = null;
    CloudTranscriptionProvider.debugPostOverride = null;
    dir.deleteSync(recursive: true);
  });
  test('secure install proof is random, persists across service objects and is not settings', () async {
    final first = await DeviceConnection().secret();
    final second = await DeviceConnection().secret();
    expect(first, second);
    expect(first, matches(RegExp(r'^[a-f0-9]{64}$')));
    expect(dir.listSync(), isEmpty);
  });
  testWidgets(
    'consent cancel sends nothing, agreed request is pending without audio and check connects same proof',
    (t) async {
      final calls = <String>[];
      DeviceConnection.debugRequest = (action, proof, label) async {
        calls.add(action);
        expect(proof, matches(RegExp(r'^[a-f0-9]{64}$')));
        return calls.length == 1
            ? 'pending'
            : calls.length == 2
            ? 'approved'
            : 'revoked';
      };
      var uploads = 0;
      CloudTranscriptionProvider.debugPostOverride =
          (u, token, id, bytes) async {
            uploads++;
            throw StateError('No upload expected');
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
      expect(find.textContaining('family-listed Google account'), findsOneWidget);
      expect(find.text('Family code'), findsNothing);
      await t.tap(find.text('Keep audio on phone'));
      await t.pumpAndSettle();
      expect(calls, isEmpty);
      await t.runAsync(() => t.tap(find.text('Connect cloud transcription')));
      await t.pumpAndSettle();
      await t.tap(find.text('Agree and request access'));
      await t.pump(const Duration(milliseconds: 500));
      await t.runAsync(() => Future.delayed(const Duration(milliseconds: 100)));
      await t.pumpAndSettle();
      expect(calls, ['request']);
      expect(
        find.textContaining('Family access is not connected yet'),
        findsOneWidget,
      );
      expect(uploads, 0);
      final proof = secure['cloud_device_installation'];
      // The dock is taller than the old NavigationBar, so this button can
      // sit just outside the settings viewport: find it in the cache extent
      // and scroll it into view instead of ensureVisible (whose onstage
      // finder cannot see it there).
      await t.scrollUntilVisible(
        find.text('Check connection', skipOffstage: false),
        80,
        scrollable: find.byType(Scrollable).last,
      );
      await t.pumpAndSettle();
      await t.runAsync(() => t.tap(find.text('Check connection')));
      await t.pump(const Duration(milliseconds: 500));
      await t.runAsync(() => Future.delayed(const Duration(milliseconds: 100)));
      await t.pumpAndSettle();
      expect(calls, ['request', 'status']);
      expect(secure['cloud_bearer_token'], proof);
      expect(uploads, 0);
      // The restyled settings groups can push this below the viewport.
      await t.scrollUntilVisible(
        find.text('Unlink this phone', skipOffstage: false),
        80,
        scrollable: find.byType(Scrollable).last,
      );
      await t.pumpAndSettle();
      expect(find.text('Unlink this phone'), findsOneWidget);
      final state =
          t.state(find.byType(NotesHomePage, skipOffstage: false)) as dynamic;
      await t.runAsync(() async {
        state.didChangeAppLifecycleState(AppLifecycleState.resumed);
        await Future.delayed(const Duration(milliseconds: 100));
      });
      await t.pumpAndSettle();
      expect(secure['cloud_bearer_token'], isNull);
      expect(find.textContaining('Access was removed'), findsOneWidget);
      expect(uploads, 0);
      t
          .state<ScaffoldMessengerState>(find.byType(ScaffoldMessenger))
          .removeCurrentSnackBar();
      await t.pumpAndSettle();
    },
  );
}
