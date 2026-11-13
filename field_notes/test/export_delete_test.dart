import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:field_notes/main.dart';
import 'package:field_notes/note.dart';
import 'package:field_notes/note_export.dart';
import 'package:field_notes/cloud_transcription.dart';
import 'package:field_notes/transcription.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'audio_playback_test.dart' show makeWavBytes;

Future<void> waitForMatches(WidgetTester tester, Finder finder, int count) async {
  // Wait for the observable asynchronous file commit, not a CI-speed guess.
  for (var i = 0; i < 200; i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
    await tester.pump();
    if (finder.evaluate().length == count) return;
  }
  expect(finder, findsNWidgets(count));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late Note note;
  setUp(() {
    dir = Directory.systemTemp.createTempSync('fn_export_delete');
    note = Note(
      id: 'selected',
      createdAt: DateTime(2026, 11, 12, 14),
      type: 'Field Visit',
      audioPath: '${dir.path}/sample.wav',
      durationSec: 2,
      transcript: 'Person 1: పంట ఆరోగ్యంగా ఉంది.\nPerson 2: फसल की जाँच करें।\nEnglish: Check the crop & water.',
      originalTranscript: 'Person 1: పంట\nPerson 2: फसल',
      details: '<literal & notes>',
      summary: 'Check irrigation.',
      speakersSeparated: true,
    );
    File(note.audioPath).writeAsBytesSync(makeWavBytes(seconds: 2));
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (call) async => dir.path,
        );
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('com.llfbandit.record/messages'),
          (call) async => null,
        );
  });
  tearDown(() {
    CloudTranscriptionProvider.debugPostOverride = null;
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  });

  test('TXT preserves edited and original speaker text, no private path, selected scope only', () async {
    final file = (await createNoteExport(
      [note],
      NoteExportFormat.txt,
      dir,
    )).single;
    final text = await file.readAsString(encoding: utf8);
    expect(text, contains(note.transcript));
    expect(text, contains(note.originalTranscript));
    expect(text, contains('Draft AI summary'));
    expect(text, contains('Not reviewed'));
    expect(text, contains('<literal & notes>'));
    expect(text, isNot(contains(note.audioPath)));
  });
  test('DOCX is real OOXML with script fonts, XML escaping and embedded licensed fonts', () async {
    final bytes = await notesDocx([note]);
    final zip = ZipDecoder().decodeBytes(bytes);
    final document = utf8.decode(
      zip.findFile('word/document.xml')!.content as List<int>,
    );
    expect(document, contains('Noto Sans Telugu'));
    expect(document, contains('Noto Sans Devanagari'));
    expect(document, contains('&lt;literal &amp; notes&gt;'));
    expect(document, isNot(contains('<literal')));
    expect(zip.findFile('word/fonts/font0.odttf')!.size, greaterThan(100000));
    final key = [
      for (var i = 0; i < 32; i += 2)
        int.parse(
          '00112233445566778899AABBCCDDEEFF'.substring(i, i + 2),
          radix: 16,
        ),
    ].reversed.toList();
    final embedded = List<int>.from(
      zip.findFile('word/fonts/font1.odttf')!.content as List<int>,
    );
    for (var i = 0; i < 32; i++) {
      embedded[i] ^= key[i % 16];
    }
    expect(
      embedded,
      await File('assets/fonts/NotoSansTelugu-Regular.ttf').readAsBytes(),
    );
    // Preserve an actual file from this exact code for native Word/PDF inspection.
    final evidence = Directory('${Directory.systemTemp.path}/field-notes-v19-export-evidence');
    evidence.createSync(recursive: true);
    await File('${evidence.path}/mixed-script.docx').writeAsBytes(bytes);
    await File('${evidence.path}/mixed-script.txt')
        .writeAsString(notesText([note]));
  });
  test('original audio unchanged and missing collection audio fails rather than silent omission', () async {
    final file = (await createNoteExport(
      [note],
      NoteExportFormat.audio,
      dir,
    )).single;
    expect(await file.readAsBytes(), makeWavBytes(seconds: 2));
    File(note.audioPath).deleteSync();
    expect(
      () => createNoteExport([note], NoteExportFormat.audio, dir),
      throwsStateError,
    );
  });
  test('backup has selected note and original bytes and no device credential/settings', () async {
    final file = (await createNoteExport(
      [note],
      NoteExportFormat.backup,
      dir,
    )).single;
    final zip = ZipDecoder().decodeBytes(await file.readAsBytes());
    final manifest = jsonDecode(
      utf8.decode(zip.findFile('manifest.json')!.content as List<int>),
    );
    expect(manifest['notes'], hasLength(1));
    expect(manifest['notes'][0]['id'], 'selected');
    expect(zip.findFile('audio/sample.wav')!.content, makeWavBytes(seconds: 2));
    expect(zip.files.map((f) => f.name), isNot(contains('settings.json')));
  });
  testWidgets(
    'delete cancelled preserves note; confirmation journals selected note and undo restores audio',
    (tester) async {
      final other = Note(
        id: 'other',
        createdAt: DateTime(2026, 11, 11),
        type: 'Other visit',
        audioPath: '',
      );
      await tester.pumpWidget(
        MaterialApp(
          home: NotesHomePage(debugDirectory: dir, debugNotes: [note, other]),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Notes'));
      await tester.pumpAndSettle();
      await tester.runAsync(
        () => tester.tap(find.byTooltip('Note actions').first),
      );
      await tester.pumpAndSettle();
      await tester.runAsync(() => tester.tap(find.text('Delete note')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Keep note'));
      await tester.pumpAndSettle();
      expect(find.byTooltip('Note actions'), findsNWidgets(2));
      await tester.runAsync(
        () => tester.tap(find.byTooltip('Note actions').first),
      );
      await tester.pumpAndSettle();
      await tester.runAsync(() => tester.tap(find.text('Delete note')));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, 'Delete note'));
      await tester.pump(const Duration(milliseconds: 400));
      await tester.runAsync(
        () => Future.delayed(const Duration(milliseconds: 100)),
      );
      await tester.pumpAndSettle();
      await waitForMatches(tester, find.byTooltip('Note actions'), 1);
      expect(find.byTooltip('Note actions'), findsOneWidget);
      expect(File(note.audioPath).existsSync(), true);
      final deleted = await tester.runAsync(
        () => NoteStore(dir: dir, fileName: 'trash.json').load(),
      );
      expect(deleted!.single.id, note.id);
      await tester.runAsync(() => tester.tap(find.text('Undo')));
      await tester.pump();
      await tester.runAsync(
        () => Future.delayed(const Duration(milliseconds: 100)),
      );
      await tester.pumpAndSettle();
      await waitForMatches(tester, find.byTooltip('Note actions'), 2);
      expect(find.byTooltip('Note actions'), findsNWidgets(2));
      expect(File(note.audioPath).existsSync(), true);
      tester
          .state<ScaffoldMessengerState>(find.byType(ScaffoldMessenger))
          .removeCurrentSnackBar();
      await tester.pumpAndSettle();
      await tester.runAsync(() => Future.delayed(const Duration(seconds: 5)));
      await tester.pumpAndSettle();
    },
  );
  testWidgets(
    'deleted note ignores delayed cloud result and clears its queue, unrelated note remains',
    (tester) async {
      final response = Completer<TranscriptResult>();
      final uploadStarted = Completer<void>();
      CloudTranscriptionProvider.debugPostOverride = (
        url,
        token,
        noteId,
        bytes,
      ) {
        uploadStarted.complete();
        return response.future;
      };
      await tester.pumpWidget(
        MaterialApp(
          home: NotesHomePage(debugDirectory: dir, debugNotes: [note]),
        ),
      );
      await tester.pumpAndSettle();
      final state = tester.state(find.byType(NotesHomePage)) as dynamic;
      state.debugConfigureCloud(
        endpoint: 'https://fixture.invalid',
        token: 'fixture',
      );
      Future<dynamic>? work;
      await tester.runAsync(() async {
        work = state.debugTranscribe(note);
      });
      for (var i = 0; i < 200 && !uploadStarted.isCompleted; i++) {
        await tester.pump();
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
      }
      expect(uploadStarted.isCompleted, isTrue);
      await tester.tap(find.text('Notes'));
      await tester.pump();
      await tester.runAsync(() => tester.tap(find.byTooltip('Note actions')));
      await tester.pumpAndSettle();
      await tester.runAsync(() => tester.tap(find.text('Delete note')));
      await tester.pump(const Duration(milliseconds: 500));
      await tester.tap(find.widgetWithText(FilledButton, 'Delete note'));
      await tester.pump(const Duration(milliseconds: 400));
      await tester.runAsync(
        () => Future.delayed(const Duration(milliseconds: 200)),
      );
      await tester.pump(const Duration(milliseconds: 400));
      await waitForMatches(tester, find.byTooltip('Note actions'), 0);
      final before = note.transcript;
      response.complete(
        const TranscriptResult(
          status: TranscriptionStatus.done,
          providerId: 'cloud',
          text: 'SHOULD NOT APPLY',
        ),
      );
      await tester.runAsync(() async {
        await work;
      });
      await tester.pumpAndSettle();
      expect(note.transcript, before);
      expect(state.cloudStatesDebug, isEmpty);
      expect(
        find.text('No notes yet. Record your first field visit.'),
        findsOneWidget,
      );
      tester
          .state<ScaffoldMessengerState>(find.byType(ScaffoldMessenger))
          .removeCurrentSnackBar();
      await tester.pumpAndSettle();
    },
  );
  testWidgets(
    'permanent delete removes selected local audio only after second confirmation',
    (t) async {
      await t.pumpWidget(
        MaterialApp(
          home: NotesHomePage(debugDirectory: dir, debugNotes: [note]),
        ),
      );
      await t.pumpAndSettle();
      await t.tap(find.text('Notes'));
      await t.pumpAndSettle();
      await t.runAsync(() => t.tap(find.byTooltip('Note actions')));
      await t.pumpAndSettle();
      await t.runAsync(() => t.tap(find.text('Delete note')));
      await t.pumpAndSettle();
      await t.tap(find.widgetWithText(FilledButton, 'Delete note'));
      await t.pump(const Duration(milliseconds: 400));
      await t.runAsync(() => Future.delayed(const Duration(milliseconds: 100)));
      await t.pumpAndSettle();
      t
          .state<ScaffoldMessengerState>(find.byType(ScaffoldMessenger))
          .removeCurrentSnackBar();
      await t.pumpAndSettle();
      await t.tap(find.byTooltip('Recently deleted'));
      await t.pumpAndSettle();
      await t.tap(find.byTooltip('Delete permanently'));
      await t.pumpAndSettle();
      await t.tap(find.text('Cancel'));
      await t.pumpAndSettle();
      expect(File(note.audioPath).existsSync(), true);
      await t.tap(find.byTooltip('Delete permanently'));
      await t.pumpAndSettle();
      await t.runAsync(() async {
        await t.tap(find.widgetWithText(FilledButton, 'Delete permanently'));
        await Future.delayed(const Duration(milliseconds: 400));
      });
      await t.pumpAndSettle();
      for (var i = 0; i < 40; i++) {
        await t.runAsync(
          () => Future.delayed(const Duration(milliseconds: 40)),
        );
        await t.pump();
      }
      expect(File(note.audioPath).existsSync(), false);
      expect(find.text('No deleted notes.'), findsOneWidget);
      final remaining = await t.runAsync(
        () => NoteStore(dir: dir, fileName: 'trash.json').load(),
      );
      expect(remaining, isEmpty);
      t
          .state<ScaffoldMessengerState>(find.byType(ScaffoldMessenger))
          .removeCurrentSnackBar();
      await t.pumpAndSettle();
    },
  );
}
