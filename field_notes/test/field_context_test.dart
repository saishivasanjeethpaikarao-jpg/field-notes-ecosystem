import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:image_picker/image_picker.dart';
import 'package:archive/archive.dart';
import 'package:field_notes/note.dart';
import 'package:field_notes/note_media.dart';
import 'package:field_notes/transfer.dart';
import 'package:field_notes/note_export.dart';
import 'package:field_notes/pages/field_context_card.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  Note note() => Note(
    id: 'context-note',
    createdAt: DateTime(2026, 11, 14, 9),
    type: 'Field Visit',
    audioPath: '',
  );
  setUp(() async {
    root = await Directory.systemTemp.createTemp('field-context-test');
  });
  tearDown(() async {
    await root.delete(recursive: true);
  });
  FieldLocation loc({double accuracy = 15, bool approximate = false}) =>
      FieldLocation(
        latitude: 17.444,
        longitude: 78.444,
        accuracyMeters: accuracy,
        measuredAt: DateTime(2026, 11, 14, 12),
        savedAt: DateTime(2026, 11, 14, 12),
        approximate: approximate,
      );
  test('old notes load without invented media/location, measured quality stays separate from label', () {
    final n = note();
    final json = n.toJson()
      ..remove('photos')
      ..remove('location')
      ..remove('placeLabel');
    final old = Note.fromJson(json);
    expect(old.photos, isEmpty);
    expect(old.location, isNull);
    n.location = loc(accuracy: 300);
    n.placeLabel = 'My corrected field';
    final restored = Note.fromJson(n.toJson());
    expect(restored.location!.needsReview, isTrue);
    expect(restored.placeLabel, 'My corrected field');
    expect(loc().freshAt(DateTime(2026, 11, 14, 12, 3)), isFalse);
    expect(loc(approximate: true).needsReview, isTrue);
    expect(FieldLocation.fromJson({'latitude': 200}), isNull);
  });
  testWidgets(
    'photo copy strips metadata into private PNG, survives backup/restore, never deletes original',
    (t) async {
      await t.runAsync(() async {
        final recorder = ui.PictureRecorder();
        ui.Canvas(recorder).drawRect(
          const ui.Rect.fromLTWH(0, 0, 900, 600),
          ui.Paint()..color = const ui.Color(0xff337744),
        );
        final image = await recorder.endRecording().toImage(900, 600);
        final data = await image.toByteData(format: ui.ImageByteFormat.png);
        image.dispose();
        final original = File('${root.path}/original.png');
        await original.writeAsBytes(data!.buffer.asUint8List());
        final store = NoteMediaStore(directory: root);
        final photo = await store.copyPhoto(XFile(original.path));
        expect(photo.path, contains('/note-photos/'));
        expect(await original.exists(), isTrue);
        final n = note()
          ..photos.add(photo)
          ..location = loc()
          ..placeLabel = 'Label';
        final backup = await exportNotes([n], File('${root.path}/backup.zip'));
        final archive = ZipDecoder().decodeBytes(await backup.readAsBytes());
        final manifest = utf8.decode(
          archive.find('manifest.json')!.content as List<int>,
        );
        expect(manifest, contains('photoFile'));
        expect(manifest, isNot(contains(root.path)));
        expect(notesText([n]), contains('accuracy +/- 15 m'));
        expect(notesText([n]), contains('not this text document'));
        final restoredRoot = Directory('${root.path}/restored');
        await restoredRoot.create();
        final (restored, result) = await importNotes(backup, restoredRoot, {});
        expect(result.imported, 1);
        expect(restored.single.photos.length, 1);
        expect(
          await File(restored.single.photos.single.path).readAsBytes(),
          await File(photo.path).readAsBytes(),
        );
        expect(restored.single.location!.latitude, 17.444);
        final docx = await notesDocx([n]);
        final docArchive = ZipDecoder().decodeBytes(docx);
        expect(
          docArchive.find('word/media/photo1.png')!.content,
          await File(photo.path).readAsBytes(),
        );
        final docXml = utf8.decode(
          docArchive.find('word/document.xml')!.content as List<int>,
        );
        expect(docXml, contains('r:embed="photo1"'));
        expect(docXml, contains('cx="5800000"'));
        expect(docXml, isNot(contains(root.path)));
        if (Platform.environment['FIELD_NOTES_CAPTURE'] == '1') {
          await File('/downloads/field-notes-photo-export.docx')
              .writeAsBytes(docx);
        }
        Map<dynamic, dynamic>? pdfArgs;
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(
              const MethodChannel('ai.arena.fieldnotes/documents'),
              (call) async {
                pdfArgs = call.arguments as Map;
                await File(pdfArgs!['path'] as String)
                    .writeAsString('pdf test seam');
                return pdfArgs!['path'];
              },
            );
        await createNoteExport([n], NoteExportFormat.pdf, root);
        expect((pdfArgs!['photos'] as List).single['path'], photo.path);
        expect(pdfArgs!['text'], contains('attached in the photo pages'));
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(
              const MethodChannel('ai.arena.fieldnotes/documents'),
              null,
            );
        await store.deleteOwned(photo);
        expect(await original.exists(), isTrue);
        expect(await File(photo.path).exists(), isFalse);
      });
    },
  );
  test('import never trusts external photo paths', () async {
    final external = File('${root.path}/private.png');
    await external.writeAsString('private');
    final n = note()
      ..photos.add(
        NotePhoto(id: 'bad', path: external.path, addedAt: DateTime.now()),
      );
    final archive = Archive();
    final manifest = utf8.encode(
      jsonEncode({
        'app': 'field-notes',
        'schemaVersion': 2,
        'notes': [n.toJson()],
      }),
    );
    archive.addFile(ArchiveFile('manifest.json', manifest.length, manifest));
    final zip = File('${root.path}/malicious.zip');
    await zip.writeAsBytes(ZipEncoder().encode(archive));
    final (notes, result) = await importNotes(zip, root, {});
    expect(notes.single.photos, isEmpty);
    expect(await external.readAsString(), 'private');
    expect(result.skippedMalformed, 1);
  });
  testWidgets(
    'photos/place card is usable, includes camera/gallery and never calls GPS until explicit consent',
    (t) async {
      final n = note()
        ..location = loc(accuracy: 350)
        ..placeLabel = 'Test field';
      var calls = 0;
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: FieldContextCard(
                note: n,
                onSaved: () async {},
                capture: () async {
                  calls++;
                  return loc();
                },
              ),
            ),
          ),
        ),
      );
      await t.pumpAndSettle();
      expect(find.text('Take photo'), findsOneWidget);
      expect(find.text('Add photos'), findsOneWidget);
      expect(
        find.textContaining('Approximate - check location'),
        findsOneWidget,
      );
      expect(calls, 0);
      await t.ensureVisible(find.text('Capture current location'));
      await t.tap(find.text('Capture current location'));
      await t.pumpAndSettle();
      expect(calls, 0);
      await t.tap(find.text('Cancel'));
      await t.pumpAndSettle();
      expect(calls, 0);
      expect(n.location!.accuracyMeters, 350);
    },
  );
}
