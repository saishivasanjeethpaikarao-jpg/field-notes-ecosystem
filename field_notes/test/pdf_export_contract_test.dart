import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:field_notes/note.dart';
import 'package:field_notes/note_export.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('ai.arena.fieldnotes/documents');
  late Directory dir;
  late Note n;
  setUp(() {
    dir = Directory.systemTemp.createTempSync('fn_pdf_contract');
    n = Note(
      id: 'pdf',
      createdAt: DateTime(2026),
      type: 'Visit',
      audioPath: '',
      transcript: 'పత్తి ఆకులు / फसल',
      noteTitle: 'Cotton visit',
      findings: 'Spots observed, not diagnosed',
    );
  });
  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
    dir.deleteSync(recursive: true);
  });
  test('PDF app channel carries separate notes, original source and only generated output path', () async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          expect(call.method, 'writePdf');
          final a = Map<String, dynamic>.from(call.arguments as Map);
          expect(a['text'], contains('Cotton visit'));
          expect(a['text'], contains(n.transcript));
          expect(a['text'], contains(n.findings));
          expect(a['photos'], isEmpty);
          final path = a['path'] as String;
          expect(path, startsWith(dir.path));
          expect(path, endsWith('.pdf'));
          File(path).writeAsStringSync('%PDF-1.7\nfixture');
          return path;
        });
    final files = await createNoteExport([n], NoteExportFormat.pdf, dir);
    expect(files.single.readAsStringSync(), startsWith('%PDF-'));
    expect(n.transcript, 'పత్తి ఆకులు / फसल');
  });
  test('native PDF failure exposes bounded reason without swallowing it or mutating notes', () async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          throw PlatformException(
            code: 'PDF_FONT_UNAVAILABLE',
            message: 'fixture',
            details: '/private/path/not-for-display',
          );
        });
    await expectLater(
      createNoteExport([n], NoteExportFormat.pdf, dir),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          allOf(
            contains('PDF_FONT_UNAVAILABLE'),
            isNot(contains('/private/path')),
          ),
        ),
      ),
    );
    expect(n.transcript, 'పత్తి ఆకులు / फसल');
    expect(n.noteTitle, 'Cotton visit');
  });
  test(
    'missing native channel is honest and never pretends PDF is generated',
    () async {
      await expectLater(
        createNoteExport([n], NoteExportFormat.pdf, dir),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('not available in this installation'),
          ),
        ),
      );
      expect(dir.listSync(), isEmpty);
    },
  );
  test(
    'native success with no file fails rather than sharing a nonexistent PDF',
    () async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async => null);
      await expectLater(
        createNoteExport([n], NoteExportFormat.pdf, dir),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('could not be created'),
          ),
        ),
      );
    },
  );
}
