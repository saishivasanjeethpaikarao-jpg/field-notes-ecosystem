import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';

import 'package:field_notes/note.dart';
import 'package:field_notes/transfer.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Directory src;
  late Directory dst;
  late Directory out;

  setUp(() {
    src = Directory.systemTemp.createTempSync('fn_xfer_src');
    dst = Directory.systemTemp.createTempSync('fn_xfer_dst');
    out = Directory.systemTemp.createTempSync('fn_xfer_out');
  });
  tearDown(() {
    src.deleteSync(recursive: true);
    dst.deleteSync(recursive: true);
    out.deleteSync(recursive: true);
  });

  Note makeNote(String id, String audioName, List<int> bytes,
      {String transcript = '',
      String original = '',
      String details = '',
      bool reviewed = false}) {
    final audio = File('${src.path}/$audioName')..writeAsBytesSync(bytes);
    return Note(
      id: id,
      createdAt: DateTime(2026, 11, 11, 9, 0),
      type: 'Field Visit',
      audioPath: audio.path,
      durationSec: 60,
      transcript: transcript,
      originalTranscript: original,
      details: details,
      reviewed: reviewed,
    );
  }

  test('export then import round-trips notes with identical data', () async {
    final notes = [
      makeNote('n1', 'rec_1.wav', List.filled(100, 7),
          transcript: 'corrected text',
          original: 'raw text',
          details: 'ordered 2 bags urea',
          reviewed: true),
      makeNote('n2', 'rec_2.wav', List.filled(50, 3)),
    ];
    final zip = await exportNotes(notes, File('${out.path}/export.zip'));
    expect(zip.existsSync(), isTrue);

    final (imported, result) = await importNotes(zip, dst, <String>{});
    expect(result.ok, isTrue);
    expect(result.imported, 2);
    expect(result.skippedExisting, 0);
    expect(result.missingAudio, 0);

    final byId = {for (final n in imported) n.id: n};
    final n1 = byId['n1']!;
    expect(n1.transcript, 'corrected text');
    expect(n1.originalTranscript, 'raw text');
    expect(n1.details, 'ordered 2 bags urea');
    expect(n1.reviewed, isTrue);
    expect(n1.createdAt, DateTime(2026, 11, 11, 9, 0));
    // Audio landed in the receiving phone's own folder, byte-identical.
    expect(File(n1.audioPath).readAsBytesSync(), List.filled(100, 7));
    expect(n1.audioPath, startsWith(dst.path));
    expect(File(byId['n2']!.audioPath).readAsBytesSync(), List.filled(50, 3));
  });

  test('importing the same export twice never duplicates a note', () async {
    final notes = [makeNote('n1', 'rec_1.wav', List.filled(10, 1))];
    final zip = await exportNotes(notes, File('${out.path}/export.zip'));
    final ids = <String>{};
    final first = await importNotes(zip, dst, ids);
    expect(first.$2.imported, 1);
    final second = await importNotes(zip, dst, ids);
    expect(second.$2.imported, 0);
    expect(second.$2.skippedExisting, 1);
  });

  test('a note whose audio is gone still imports, marked as missing', () async {
    final ghost = Note(
        id: 'g1',
        createdAt: DateTime(2026, 11, 10),
        type: 'Field Visit',
        audioPath: '${src.path}/deleted.wav',
        durationSec: 30,
        transcript: 'kept text');
    final zip = await exportNotes([ghost], File('${out.path}/export.zip'));
    final (imported, result) = await importNotes(zip, dst, <String>{});
    expect(result.imported, 1);
    expect(result.missingAudio, 1);
    expect(imported.single.transcript, 'kept text');
    expect(imported.single.audioPath, isEmpty);
  });

  test('two exports with the same audio name never overwrite each other',
      () async {
    // Export a's zip first, then let b reuse the same source file name.
    final a = makeNote('a1', 'rec.wav', List.filled(10, 1));
    final zipA = await exportNotes([a], File('${out.path}/a.zip'));
    final b = makeNote('b1', 'rec.wav', List.filled(10, 9));
    final zipB = await exportNotes([b], File('${out.path}/b.zip'));
    final ids = <String>{};
    final ra = await importNotes(zipA, dst, ids);
    final rb = await importNotes(zipB, dst, ids);
    expect(ra.$1.single.audioPath, isNot(rb.$1.single.audioPath));
    expect(File(ra.$1.single.audioPath).readAsBytesSync(), List.filled(10, 1));
    expect(File(rb.$1.single.audioPath).readAsBytesSync(), List.filled(10, 9));
  });

  test('a non-export file is rejected with a clear error', () async {
    final junk = File('${out.path}/junk.zip')..writeAsBytesSync([1, 2, 3, 4]);
    final (_, result) = await importNotes(junk, dst, <String>{});
    expect(result.ok, isFalse);
    expect(result.error, isNotEmpty);
  });

  test('a malformed note entry is skipped, not fatal', () async {
    final good = makeNote('g1', 'rec_g.wav', List.filled(10, 5));
    final zip = await exportNotes([good], File('${out.path}/m.zip'));
    // Corrupt the manifest: one good entry, one malformed one.
    final archive = ZipDecoder().decodeBytes(zip.readAsBytesSync());
    final manifest = archive.files
        .firstWhere((f) => f.name == 'manifest.json');
    final j = jsonDecode(utf8.decode(manifest.content as List<int>));
    (j['notes'] as List).add('this is not a note object');
    final rebuilt = Archive();
    for (final f in archive.files) {
      if (f.name == 'manifest.json') continue; // replaced below
      rebuilt.addFile(ArchiveFile(
          f.name, (f.content as List<int>).length, f.content));
    }
    // add the corrupted manifest
    final mBytes = utf8.encode(jsonEncode(j));
    rebuilt.addFile(ArchiveFile('manifest.json', mBytes.length, mBytes));
    final corrupted = File('${out.path}/corrupt.zip')
      ..writeAsBytesSync(ZipEncoder().encode(rebuilt)!);
    final (imported, result) =
        await importNotes(corrupted, dst, <String>{});
    expect(result.ok, isTrue);
    expect(imported.map((n) => n.id), contains('g1'));
    expect(result.skippedMalformed, 1);
  });

  test('an oversized zip is rejected before extraction', () async {
    final big = File('${out.path}/big.zip');
    // Sparse file: instant 320 MB without writing real data.
    final raf = big.openSync(mode: FileMode.write);
    raf.setPositionSync(320 * 1024 * 1024 - 1);
    raf.writeByteSync(0);
    raf.closeSync();
    final (_, result) = await importNotes(big, dst, <String>{});
    expect(result.ok, isFalse);
    expect(result.error, contains('too large'));
  });

  test('audio entries outside the extension whitelist are not written',
      () async {
    final note = makeNote('w1', 'evil.sh', List.filled(10, 1));
    final zip = await exportNotes([note], File('${out.path}/w.zip'));
    final (imported, result) = await importNotes(zip, dst, <String>{});
    expect(result.ok, isTrue);
    expect(imported.single.audioPath, isEmpty);
    expect(result.missingAudio, 1);
  });
}
