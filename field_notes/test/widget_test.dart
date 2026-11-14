import 'dart:io';

import 'package:clock/clock.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:field_notes/main.dart';
import 'package:field_notes/note.dart';

void main() {
  group('formatDuration', () {
    test('formats zero, seconds, and minutes', () {
      expect(formatDuration(0), '00:00');
      expect(formatDuration(7), '00:07');
      expect(formatDuration(65), '01:05');
      expect(formatDuration(599), '09:59');
    });
  });

  group('Note json', () {
    test('round-trips all fields including recovered', () {
      final n = Note(
        id: '1',
        createdAt: DateTime(2026, 11, 11, 9, 30),
        type: 'Field Visit',
        audioPath: '/tmp/a.m4a',
        durationSec: 125,
        transcript: 'hello',
        recovered: true,
      );
      final back = Note.fromJson(n.toJson());
      expect(back.id, '1');
      expect(back.createdAt, DateTime(2026, 11, 11, 9, 30));
      expect(back.durationSec, 125);
      expect(back.transcript, 'hello');
      expect(back.recovered, isTrue);
    });

    test('defaults survive notes written by the v1.0.0 build', () {
      final back = Note.fromJson({
        'id': '2',
        'createdAt': '2026-11-11T09:30:00.000',
        'type': 'Field Visit',
        'audioPath': '/tmp/b.m4a',
        'durationSec': 3,
        'transcript': '',
      });
      expect(back.recovered, isFalse);
    });
  });

  group('audioAvailable', () {
    test('false for empty path, missing file, and zero-byte file', () {
      final dir = Directory.systemTemp.createTempSync('fn_av');
      addTearDown(() => dir.deleteSync(recursive: true));
      Note mk(String p) => Note(
          id: 'x', createdAt: DateTime.now(), type: 'Field Visit', audioPath: p);
      expect(audioAvailable(mk('')), isFalse);
      expect(audioAvailable(mk('${dir.path}/nope.m4a')), isFalse);
      File('${dir.path}/empty.m4a').writeAsBytesSync([]);
      expect(audioAvailable(mk('${dir.path}/empty.m4a')), isFalse);
      File('${dir.path}/ok.m4a').writeAsBytesSync([1, 2, 3]);
      expect(audioAvailable(mk('${dir.path}/ok.m4a')), isTrue);
    });
  });

  group('NoteStore', () {
    test('save/load round-trip, and save is atomic (no .tmp left)', () async {
      final dir = Directory.systemTemp.createTempSync('fn_store');
      addTearDown(() => dir.deleteSync(recursive: true));
      final store = NoteStore(dir: dir);
      final notes = [
        Note(
            id: '1',
            createdAt: DateTime(2026, 11, 11),
            type: 'Field Visit',
            audioPath: '/tmp/a.m4a',
            durationSec: 10),
      ];
      await store.save(notes);
      expect(File('${dir.path}/notes.json.tmp').existsSync(), isFalse);
      final loaded = await store.load();
      expect(loaded.length, 1);
      expect(loaded.first.id, '1');
      expect(loaded.first.durationSec, 10);
    });

    test('corrupt notes.json loads as empty instead of crashing', () async {
      final dir = Directory.systemTemp.createTempSync('fn_store2');
      addTearDown(() => dir.deleteSync(recursive: true));
      File('${dir.path}/notes.json').writeAsStringSync('{not json');
      final loaded = await NoteStore(dir: dir).load();
      expect(loaded, isEmpty);
    });
  });

  group('RecordingSession recovery', () {
    test('marker plus surviving audio becomes a recovered note', () async {
      final dir = Directory.systemTemp.createTempSync('fn_rec');
      addTearDown(() => dir.deleteSync(recursive: true));
      final audio = File('${dir.path}/rec_1.m4a')
        ..writeAsBytesSync(List.filled(100, 1));
      final session = RecordingSession(dir: dir);
      await session.mark(audio.path, DateTime(2026, 11, 11, 8, 0));
      final note = await session.recover();
      expect(note, isNotNull);
      expect(note!.recovered, isTrue);
      expect(note.audioPath, audio.path);
      expect(note.createdAt, DateTime(2026, 11, 11, 8, 0));
      // A valid marker survives until durable note persistence acknowledges it.
      expect((await session.recover())!.id, note.id);
      await session.clear();
      expect(await session.recover(), isNull);
    });

    test('marker with missing or empty audio recovers nothing', () async {
      final dir = Directory.systemTemp.createTempSync('fn_rec2');
      addTearDown(() => dir.deleteSync(recursive: true));
      final session = RecordingSession(dir: dir);
      await session.mark('${dir.path}/gone.m4a', DateTime.now());
      expect(await session.recover(), isNull);
      File('${dir.path}/empty.m4a').writeAsBytesSync([]);
      await session.mark('${dir.path}/empty.m4a', DateTime.now());
      expect(await session.recover(), isNull);
    });

    test('no marker recovers nothing', () async {
      final dir = Directory.systemTemp.createTempSync('fn_rec3');
      addTearDown(() => dir.deleteSync(recursive: true));
      expect(await RecordingSession(dir: dir).recover(), isNull);
    });
  });

  testWidgets('home shows record affordance and empty state',
      (WidgetTester tester) async {
    await tester.pumpWidget(const FieldNotesApp());
    await tester.pump();
    // Notes home is the landing tab.
    expect(find.text('Field Notes'), findsOneWidget);
    expect(
      find.text('No notes yet. Record your first field visit.'),
      findsOneWidget,
    );
    // The dock's center button is the record affordance.
    expect(find.text('RECORD'), findsOneWidget);
    await tester.tap(find.text('RECORD'));
    await tester.pumpAndSettle();
    expect(find.text('Ready'), findsOneWidget);
    expect(find.byIcon(Icons.mic), findsWidgets);
  });

  testWidgets('speaker-labelled transcript renders as person entries with a real correct-it control',
      (WidgetTester tester) async {
    final note = Note(
        id: 'sp1',
        createdAt: DateTime(2026, 11, 11, 9, 0),
        type: 'Field Visit',
        audioPath: '/tmp/a.wav',
        durationSec: 60,
        transcript: 'Person 1: leaf spot on cotton\nPerson 2: revisit Monday',
        originalTranscript:
            'Person 1: leaf spot on cotton\nPerson 2: revisit Monday')
      ..speakersSeparated = true;
    tester.view.physicalSize = const Size(800, 2400);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester
        .pumpWidget(MaterialApp(home: NotesHomePage(debugNotes: [note])));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('note-card-sp1')));
    await tester.pumpAndSettle();
    expect(find.text('Person 1'), findsOneWidget);
    expect(find.text('Person 2'), findsOneWidget);
    expect(find.text('revisit Monday'), findsOneWidget);
    // Correct it is a real control: it opens the editable transcript.
    // The Reminder card can push it past the viewport, so scroll to it.
    await tester.ensureVisible(find.text('Correct it', skipOffstage: false));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Correct it'));
    await tester.pumpAndSettle();
    expect(find.byType(TextField).first, findsOneWidget);
    await tester.enterText(find.byType(TextField).first,
        'Person 1: leaf spot on cotton, corrected\nPerson 2: revisit Monday');
    await tester.pumpAndSettle();
    expect(find.textContaining('Edited - original transcript kept', skipOffstage: false),
        findsOneWidget);
  });

  testWidgets('profile set up stores locally and personalizes the greeting',
      (WidgetTester tester) async {
    // The greeting is time-of-day aware; pin the clock so the test does
    // not depend on the wall clock it happens to run at.
    await withClock(Clock.fixed(DateTime(2026, 11, 13, 9)), () async {
    final dir = Directory.systemTemp.createTempSync('fn_profile');
    addTearDown(() => dir.deleteSync(recursive: true));
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('com.llfbandit.record/messages'),
      (c) async => null,
    );
    await tester.pumpWidget(
      MaterialApp(home: NotesHomePage(debugNotes: [], debugDirectory: dir)),
    );
    await tester.pumpAndSettle();
    expect(find.text('Good morning'), findsOneWidget);
    await tester.tap(find.text('Settings'));
    await tester.pumpAndSettle();
    expect(find.text('Your profile'), findsOneWidget);
    await tester.tap(find.text('Set up'));
    await tester.pumpAndSettle();
    await tester.enterText(
        find.widgetWithText(TextField, 'Name'), 'Amma garu');
    await tester.tap(find.text('Telugu'));
    await tester.tap(find.text('English'));
    await tester.pumpAndSettle();
    // Real file write: let the async save complete (same pattern the
    // device-connection flow uses for real IO in tests).
    await tester.runAsync(() => tester.tap(find.text('Save')));
    await tester.pump(const Duration(milliseconds: 100));
    await tester.runAsync(() => Future.delayed(const Duration(milliseconds: 100)));
    await tester.pumpAndSettle();
    expect(find.text('Amma garu'), findsOneWidget);
    expect(find.text('Prefers Telugu, English'), findsOneWidget);
    await tester.tap(find.text('Notes'));
    await tester.pumpAndSettle();
    expect(find.text('Good morning, Amma garu'), findsOneWidget);
    // Persisted in settings.json on this phone, not anywhere else.
    final saved = File('${dir.path}/settings.json').readAsStringSync();
    expect(saved, contains('profileName'));
    expect(saved, contains('Amma garu'));
    });
  });

  testWidgets('notes search filters the list', (WidgetTester tester) async {
    final notes = [
      Note(
          id: 's1',
          createdAt: DateTime(2026, 11, 10, 9, 0),
          type: 'Field Visit',
          audioPath: '/tmp/a.wav',
          durationSec: 60,
          transcript: 'leaf spot on cotton in north plot'),
      Note(
          id: 's2',
          createdAt: DateTime(2026, 11, 11, 9, 0),
          type: 'Field Visit',
          audioPath: '/tmp/b.wav',
          durationSec: 60,
          transcript: 'ordered urea for the paddy'),
    ];
    await tester.pumpWidget(MaterialApp(home: NotesHomePage(debugNotes: notes)));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Notes'));
    await tester.pumpAndSettle();
    expect(find.textContaining('leaf spot'), findsWidgets);
    expect(find.textContaining('urea'), findsWidgets);
    await tester.enterText(find.byType(TextField).first, 'urea');
    await tester.pumpAndSettle();
    expect(find.textContaining('leaf spot'), findsNothing);
    expect(find.textContaining('urea'), findsWidgets);
  });

  testWidgets('a "before Friday" mention is labeled a deadline',
      (WidgetTester tester) async {
    final note = Note(
        id: 'd1',
        createdAt: DateTime(2026, 11, 11, 9, 0),
        type: 'Field Visit',
        audioPath: '/tmp/c.wav',
        durationSec: 60,
        transcript: 'We should spray before Friday.');
    await tester.pumpWidget(MaterialApp(home: NotesHomePage(debugNotes: [note])));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Notes'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('note-card-d1')));
    await tester.pumpAndSettle();
    // The recording card sits above the dates card; scroll it into view.
    await tester.scrollUntilVisible(
        find.textContaining('Mentioned as a deadline'), 120.0,
        scrollable: find.byType(Scrollable).first);
    await tester.pumpAndSettle();
    expect(find.textContaining('Mentioned as a deadline'), findsOneWidget);
  });

  testWidgets('leaving review with unsaved edits asks first',
      (WidgetTester tester) async {
    final note = Note(
        id: 'u1',
        createdAt: DateTime(2026, 11, 11, 9, 0),
        type: 'Field Visit',
        audioPath: '/tmp/d.wav',
        durationSec: 60,
        transcript: 'original words');
    await tester.pumpWidget(MaterialApp(home: NotesHomePage(debugNotes: [note])));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Notes'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('note-card-u1')));
    await tester.pumpAndSettle();
    expect(find.text('Field visit note'), findsOneWidget);
    await tester.scrollUntilVisible(find.text('Draft transcript'),120, scrollable:find.byWidgetPredicate((w)=>w is Scrollable && w.restorationId!='editable'));
    await tester.enterText(
        find.byType(TextField).first, 'original words, edited');
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.chevron_left));
    await tester.pumpAndSettle();
    expect(find.text('Discard changes?'), findsOneWidget);
    await tester.tap(find.text('Keep editing'));
    await tester.pumpAndSettle();
    expect(find.text('Field visit note'), findsOneWidget);
    await tester.tap(find.byIcon(Icons.chevron_left));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Discard'));
    await tester.pumpAndSettle();
    expect(find.text('Field visit note'), findsNothing);
  });
}
