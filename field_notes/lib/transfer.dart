import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';

import 'note.dart';

/// Export and import of notes with their audio, as one zip.
///
/// Layout inside the zip:
///   manifest.json - schema version, export time and one entry per note with
///                   all its fields (ids, timestamps, raw + corrected
///                   transcripts, user details, reviewed flag) so a note
///                   means the same thing on the other device
///   audio/<file>  - the recording each note points to
///
/// Import dedups by note id: importing the same export twice, or into a
/// phone that already has some of the notes, never creates duplicates.
const transferSchemaVersion = 2;

class ImportResult {
  final int imported;
  final int skippedExisting;
  final int missingAudio;
  final int skippedMalformed;
  final String? error;

  const ImportResult({
    this.imported = 0,
    this.skippedExisting = 0,
    this.missingAudio = 0,
    this.skippedMalformed = 0,
    this.error,
  });

  bool get ok => error == null;
}

/// Builds the export zip for [notes] and returns the file. Audio that is
/// already gone from the phone is left out and the note is marked, so the
/// receiving side knows the recording is missing rather than silently
/// getting a smaller zip.
Future<File> exportNotes(List<Note> notes, File outFile) async {
  final archive = Archive();
  final manifestNotes = <Map<String, dynamic>>[];
  for (final n in notes) {
    final entry = n.toJson();
    if (audioAvailable(n)) {
      final name = n.audioPath.split('/').last;
      final bytes = await File(n.audioPath).readAsBytes();
      archive.addFile(ArchiveFile('audio/$name', bytes.length, bytes));
      entry['audioFile'] = 'audio/$name';
    } else {
      entry['audioFile'] = null;
    }
    // Export no private device paths. Only explicitly selected note media.
    entry['audioPath'] = '';
    final photos = <Map<String, dynamic>>[];
    for (var i = 0; i < n.photos.length; i++) {
      final photo = n.photos[i], file = File(n.photos[i].path);
      if (!await file.exists())
        throw StateError(
          'A saved photo is missing. Restore it or remove its reference before creating a backup.',
        );
      final bytes = await file.readAsBytes();
      if (bytes.length > 25 * 1024 * 1024)
        throw StateError('A photo is too large to back up.');
      final name = 'photos/${manifestNotes.length}-$i.png';
      archive.addFile(ArchiveFile(name, bytes.length, bytes));
      photos.add({...photo.toJson(), 'path': '', 'photoFile': name});
    }
    entry['photos'] = photos;
    manifestNotes.add(entry);
  }
  final manifest = jsonEncode({
    'app': 'field-notes',
    'schemaVersion': transferSchemaVersion,
    'exportedAt': DateTime.now().toIso8601String(),
    'notes': manifestNotes,
  });
  final manifestBytes = utf8.encode(manifest);
  archive.addFile(
    ArchiveFile('manifest.json', manifestBytes.length, manifestBytes),
  );
  final zipBytes = ZipEncoder().encode(archive);
  await outFile.writeAsBytes(zipBytes, flush: true);
  return outFile;
}

/// Imports a previously exported zip. [docsDir] is where imported audio is
/// written; [existingIds] dedups against notes already on this phone.
/// Returns the imported notes (new ids only) plus counts.
Future<(List<Note>, ImportResult)> importNotes(
  File zipFile,
  Directory docsDir,
  Set<String> existingIds,
) async {
  // Hardening limits: a hostile or corrupt file must not be able to fill the
  // phone's storage, write outside the app's documents directory, or crash
  // the import on one bad entry.
  const maxZipBytes = 300 * 1024 * 1024; // 300 MB compressed
  const maxEntryBytes = 300 * 1024 * 1024; // 300 MB per extracted file
  const maxTotalBytes = 1024 * 1024 * 1024; // 1 GB extracted in total
  const maxNotes = 5000;
  const audioExtensions = {'.wav', '.m4a'};

  if (await zipFile.length() > maxZipBytes) {
    return (
      <Note>[],
      const ImportResult(
        error: 'That export file is too large to import on this phone.',
      ),
    );
  }
  Archive archive;
  try {
    archive = ZipDecoder().decodeBytes(await zipFile.readAsBytes());
  } catch (_) {
    return (
      <Note>[],
      const ImportResult(error: 'That file is not a Field Notes export.'),
    );
  }
  // Reject zip bombs before writing anything: check the declared sizes.
  var declaredTotal = 0;
  for (final f in archive.files) {
    if (!f.isFile) continue;
    declaredTotal += f.size;
    if (f.size > maxEntryBytes || declaredTotal > maxTotalBytes) {
      return (
        <Note>[],
        const ImportResult(
          error: 'That export file is too large to import on this phone.',
        ),
      );
    }
  }
  final manifestFile = archive.files
      .where((f) => f.isFile && f.name == 'manifest.json')
      .firstOrNull;
  if (manifestFile == null) {
    return (
      <Note>[],
      const ImportResult(error: 'That file is not a Field Notes export.'),
    );
  }
  final Map<String, dynamic> manifest;
  try {
    manifest = jsonDecode(
      utf8.decode(manifestFile.content as List<int>),
    ) as Map<String, dynamic>;
  } catch (_) {
    return (
      <Note>[],
      const ImportResult(
        error: 'The export file is damaged and cannot be read.',
      ),
    );
  }
  if (![1, transferSchemaVersion].contains(manifest['schemaVersion']) ||
      manifest['app'] != 'field-notes') {
    return (
      <Note>[],
      const ImportResult(
        error: 'This export comes from a different version of the app. Update the app and try again.',
      ),
    );
  }
  final imported = <Note>[];
  var skipped = 0;
  var missing = 0;
  var malformed = 0;
  final list = (manifest['notes'] as List?) ?? const [];
  if (list.length > maxNotes) {
    return (
      <Note>[],
      const ImportResult(
        error: 'That export holds more notes than the app can import.',
      ),
    );
  }
  for (final raw in list) {
    // One malformed entry must not fail the whole import.
    final Note note;
    final String? audioEntry;
    try {
      final j = raw as Map<String, dynamic>;
      note = Note.fromJson(j);
      audioEntry = j['audioFile'] as String?;
    } catch (_) {
      malformed++;
      continue;
    }
    if (existingIds.contains(note.id)) {
      skipped++;
      continue;
    }
    if (audioEntry == null) {
      note.audioPath = '';
      missing++;
    } else {
      final base = audioEntry.split('/').last;
      final dot = base.lastIndexOf('.');
      final ext = dot >= 0 ? base.substring(dot).toLowerCase() : '';
      final zf = archive.files
          .where((f) => f.isFile && f.name == audioEntry)
          .firstOrNull;
      if (zf == null || !audioExtensions.contains(ext)) {
        note.audioPath = '';
        missing++;
      } else {
        // Sanitize the note id and use only the entry's basename, so the
        // output path can never escape the app's documents directory.
        final safeId = note.id.replaceAll(RegExp(r'[^A-Za-z0-9_-]'), '_');
        final name = '${safeId}_$base';
        final out = File('${docsDir.path}/$name');
        await out.writeAsBytes(zf.content as List<int>, flush: true);
        note.audioPath = out.path;
      }
    }
    // Never trust paths stored in an imported manifest, even old local paths.
    final rawPhotos = raw['photos'] as List? ?? [];
    note.photos = [];
    if (rawPhotos.length > 100) {
      malformed++;
      continue;
    }
    for (var i = 0; i < rawPhotos.length; i++) {
      final photo = NotePhoto.fromJson(rawPhotos[i]);
      final entryName = rawPhotos[i] is Map ? rawPhotos[i]['photoFile'] : null;
      if (photo == null || entryName is! String) {
        malformed++;
        continue;
      }
      final zf = archive.files
          .where((f) => f.isFile && f.name == entryName)
          .firstOrNull;
      if (zf == null || zf.size > 25 * 1024 * 1024) {
        malformed++;
        continue;
      }
      final bytes = zf.content as List<int>;
      if (bytes.length < 24 ||
          bytes.take(8).join(',') != '137,80,78,71,13,10,26,10') {
        malformed++;
        continue;
      }
      final dimensions = ByteData.sublistView(
        Uint8List.fromList(bytes.sublist(16, 24)),
      );
      final width = dimensions.getUint32(0), height = dimensions.getUint32(4);
      if (width < 1 || height < 1 || width > 2048 || height > 2048) {
        malformed++;
        continue;
      }
      final safeId = note.id.replaceAll(RegExp(r'[^A-Za-z0-9_-]'), '_');
      final media = Directory('${docsDir.path}/note-photos');
      await media.create(recursive: true);
      final out = File(
        '${media.path}/${safeId}_${DateTime.now().microsecondsSinceEpoch}_$i.png',
      );
      await out.writeAsBytes(bytes, flush: true);
      note.photos.add(
        NotePhoto(
          id: photo.id,
          path: out.path,
          addedAt: photo.addedAt,
          caption: photo.caption,
        ),
      );
    }
    imported.add(note);
    existingIds.add(note.id);
  }
  return (
    imported,
    ImportResult(
      imported: imported.length,
      skippedExisting: skipped,
      missingAudio: missing,
      skippedMalformed: malformed,
    ),
  );
}
