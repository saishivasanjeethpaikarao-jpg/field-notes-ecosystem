import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:field_notes/permission_setup.dart';
import 'package:field_notes/place_lookup.dart';
import 'package:field_notes/note.dart';
import 'package:field_notes/pages/structured_notes_card.dart';
import 'package:field_notes/note_export.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));
  test(
    'denied OS permission is prompted once and never silently reprompted',
    () async {
      var requests = 0;
      const channel = MethodChannel('flutter.baseflow.com/permissions/methods');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            if (call.method == 'checkPermissionStatus') return 0;
            if (call.method == 'requestPermissions') {
              requests++;
              return {Permission.microphone.value: 0};
            }
            return false;
          });
      addTearDown(
        () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null),
      );
      expect(
        await AppPermissions.requestOnce(Permission.microphone),
        PermissionStatus.denied,
      );
      expect(
        await AppPermissions.requestOnce(Permission.microphone),
        PermissionStatus.denied,
      );
      expect(requests, 1);
      expect(await AppPermissions.needsSetup(), isTrue);
      await AppPermissions.finishSetup();
      expect(await AppPermissions.needsSetup(), isFalse);
    },
  );
  test(
    'system geocoder unavailable is honest, successful name is preserved',
    () async {
      const channel = MethodChannel('ai.arena.fieldnotes/location');
      var fail = true;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            if (fail) throw PlatformException(code: 'unavailable');
            return 'Village, Mandal, District';
          });
      addTearDown(
        () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null),
      );
      expect(await lookupPlace(17, 78), '');
      fail = false;
      expect(await lookupPlace(17, 78), 'Village, Mandal, District');
      final p = FieldLocation(
        latitude: 17,
        longitude: 78,
        accuracyMeters: 100,
        measuredAt: DateTime(2026),
        savedAt: DateTime(2026),
        resolvedPlace: 'Village, Mandal',
      );
      expect(
        FieldLocation.fromJson(p.toJson())!.resolvedPlace,
        p.resolvedPlace,
      );
      final old = p.toJson()..remove('resolvedPlace');
      expect(FieldLocation.fromJson(old)!.resolvedPlace, '');
    },
  );
  test('proper notes are separate persisted exported and not rewritten by transcription', () {
    final n = Note(
      id: 'n',
      createdAt: DateTime(2026),
      type: 'Field Visit',
      audioPath: '',
      transcript: 'Original words',
      noteTitle: 'Cotton visit',
      findings: 'User finding',
      observations: 'User observation',
      followUps: 'User task',
    );
    final copy = Note.fromJson(n.toJson());
    expect(copy.noteTitle, 'Cotton visit');
    expect(notesText([copy]), contains('User finding'));
    expect(notesText([copy]), contains('Original words'));
    final draft = draftNoteExcerpts('Check cotton. No date was agreed.');
    expect(draft, '• Check cotton.\n• No date was agreed.');
    expect(copy.followUps, 'User task');
  });
  testWidgets('Notes editor saves independently and rolls back failed writes', (
    t,
  ) async {
    final n = Note(
      id: 'n',
      createdAt: DateTime(2026),
      type: 'Field Visit',
      audioPath: '',
      transcript: 'Original',
    );
    var fail = true;
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: StructuredNotesCard(
            note: n,
            onSaved: () async {
              if (fail) throw StateError('disk');
            },
          ),
        ),
      ),
    );
    await t.tap(find.text('Create notes'));
    await t.pumpAndSettle();
    await t.enterText(find.byType(TextField).first, 'Visit title');
    await t.ensureVisible(find.text('Save notes'));
    await t.tap(find.text('Save notes'));
    await t.pumpAndSettle();
    expect(n.noteTitle, '');
    expect(n.transcript, 'Original');
    fail = false;
    await t.tap(find.text('Create notes'));
    await t.pumpAndSettle();
    await t.enterText(find.byType(TextField).first, 'Visit title');
    await t.ensureVisible(find.text('Save notes'));
    await t.tap(find.text('Save notes'));
    await t.pumpAndSettle();
    expect(n.noteTitle, 'Visit title');
    expect(n.transcript, 'Original');
  });
  test('Android recording service has explicit microphone type and no background location', () {
    final manifest = File('android/app/src/main/AndroidManifest.xml')
        .readAsStringSync();
    expect(
      manifest,
      contains('android.permission.FOREGROUND_SERVICE_MICROPHONE'),
    );
    expect(manifest, contains('android:foregroundServiceType="microphone"'));
    expect(
      manifest,
      contains('com.pravera.flutter_foreground_task.service.ForegroundService'),
    );
    expect(manifest, isNot(contains('ACCESS_BACKGROUND_LOCATION')));
  });
}
