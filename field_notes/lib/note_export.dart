import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:intl/intl.dart';
import 'package:flutter/services.dart';

import 'note.dart';
import 'transfer.dart';

enum NoteExportFormat { audio, txt, pdf, docx, backup }

String exportLabel(NoteExportFormat f) => switch (f) {
  NoteExportFormat.audio => 'Original audio (WAV / M4A)',
  NoteExportFormat.txt => 'Text document (.txt)',
  NoteExportFormat.pdf => 'PDF document (.pdf)',
  NoteExportFormat.docx => 'Word document (.docx)',
  NoteExportFormat.backup => 'Restorable backup (.zip)',
};
String exportMime(NoteExportFormat f) => switch (f) {
  NoteExportFormat.audio => 'audio/wav',
  NoteExportFormat.txt => 'text/plain',
  NoteExportFormat.pdf => 'application/pdf',
  NoteExportFormat.docx =>
    'application/vnd.openxmlformats-officedocument.wordprocessingml.document',
  NoteExportFormat.backup => 'application/zip',
};
String notesText(List<Note> notes, {bool imagesEmbedded = false}) {
  final out = StringBuffer('FIELD NOTES\n${notes.length} note(s)\n\n');
  for (final n in notes) {
    out.writeln(
      '${n.type} | ${DateFormat('d MMM yyyy, h:mm a').format(n.createdAt)} (${n.createdAt.isUtc ? 'UTC' : 'device local time'})',
    );
    out.writeln(
      'Duration: ${n.durationSec} seconds | ${n.reviewed ? "Reviewed" : "Not reviewed"}',
    );
    if (n.noteTitle.isNotEmpty ||
        n.findings.isNotEmpty ||
        n.observations.isNotEmpty ||
        n.followUps.isNotEmpty) {
      out.writeln(
        'NOTES${n.notesDraft ? (n.notesOrigin == 'cloudflare-gemma4' ? " - unreviewed AI draft, check quotes and missing details" : " - unreviewed transcript excerpts") : " - user edited"}',
      );
      if (n.noteTitle.isNotEmpty) out.writeln('Title: ${n.noteTitle}');
      if (n.findings.isNotEmpty)
        out.writeln('Key findings / source excerpts\n${n.findings}');
      if (n.observations.isNotEmpty)
        out.writeln('Observations\n${n.observations}');
      if (n.followUps.isNotEmpty) out.writeln('Follow-ups\n${n.followUps}');
      if (n.notesEvidence.isNotEmpty)
        out.writeln(
          'Draft source quotes (support is not guaranteed)\n${n.notesEvidence}',
        );
      out.writeln();
    }
    if (n.summary.isNotEmpty)
      out.writeln(
        'Draft AI summary (check against transcript)\n${n.summary}\n',
      );
    out.writeln(
      'Transcript${n.isEdited ? " (edited)" : ""}\n${n.transcript.isEmpty ? "Not transcribed" : n.transcript}\n',
    );
    if (n.isEdited)
      out.writeln('Original transcript (unchanged)\n${n.originalTranscript}\n');
    if (n.details.isNotEmpty) out.writeln('Added details\n${n.details}\n');
    if (n.placeLabel.isEmpty && n.location?.resolvedPlace.isNotEmpty == true)
      out.writeln(
        'Place (phone-suggested, check before use): ${n.location!.resolvedPlace}',
      );
    if (n.placeLabel.isNotEmpty)
      out.writeln('Place (user-entered, not verified): ${n.placeLabel}');
    final location = n.location;
    if (location != null)
      out.writeln(
        'Location: ${location.coordinates} | accuracy +/- ${location.accuracyMeters.round()} m | measured ${location.measuredAt.toIso8601String()} | ${location.needsReview ? "Approximate / needs review" : "Phone measurement, not guaranteed exact"}. Capture-time location, not proof of visit location.',
      );
    if (n.photos.isNotEmpty)
      out.writeln(
        imagesEmbedded
            ? 'Photos: ${n.photos.length} saved photo(s), attached in the photo pages below.'
            : 'Photos: ${n.photos.length} saved photo(s). Photo files are included in Restorable backup, not this text document.',
      );
    if (n.transcriptionEngine.isNotEmpty)
      out.writeln('Transcription engine: ${n.transcriptionEngine}');
    if (n.transcriptionProvider.isNotEmpty)
      out.writeln('Transcription provider: ${n.transcriptionProvider}');
    out.writeln(
      'Language setting: ${n.transcriptionLanguage} (not a verified detected language)',
    );
    for (final old in n.previousTranscripts)
      out.writeln('Earlier transcript retained (not current)\n$old\n');
    for (final old in n.previousGeneratedSummaries)
      out.writeln(
        'Earlier unverified AI draft (not from current transcript)\n$old\n',
      );
    if (n.speakerSpans.isNotEmpty) {
      out.writeln(
        'Draft audio speaker groups (automated, check against original; not verified identities)',
      );
      final labelled = labelTimedTranscript(
        n.originalTranscript,
        n.timedTranscript,
        n.speakerSpans,
      );
      if (labelled != null)
        out.writeln(labelled);
      else
        for (final s in n.speakerSpans) {
          out.writeln(
            '${s.label}: ${s.start.toStringAsFixed(1)}-${s.end.toStringAsFixed(1)} seconds',
          );
        }
    }
    if (n.speakersSeparated == false && n.speakerSpans.isEmpty)
      out.writeln('Speakers were not separated.');
    out.writeln('----------------------------------------\n');
  }
  return out.toString();
}

String _xml(String s) => s
    .replaceAll('&', '&amp;')
    .replaceAll('<', '&lt;')
    .replaceAll('>', '&gt;')
    .replaceAll('"', '&quot;')
    .replaceAll("'", '&apos;');
String _font(int rune) => rune >= 0x0C00 && rune <= 0x0C7F
    ? 'Noto Sans Telugu'
    : rune >= 0x0900 && rune <= 0x097F
    ? 'Noto Sans Devanagari'
    : 'Noto Sans';

/// Creates standards-based OOXML, with embedded, OFL-licensed Noto fonts.
/// Script runs let Word shape Telugu and Hindi, rather than drawing glyphs.
Future<Uint8List> notesDocx(List<Note> notes) async {
  await _checkPhotoExportSize(notes);
  final archive = Archive();
  void add(String name, List<int> bytes) =>
      archive.addFile(ArchiveFile(name, bytes.length, bytes));
  void text(String name, String value) => add(name, utf8.encode(value));
  final body = StringBuffer();
  for (final line in notesText(notes, imagesEmbedded: true).split('\n')) {
    body.write('<w:p><w:pPr><w:spacing w:after="120"/></w:pPr>');
    var run = StringBuffer();
    String? family;
    void flush() {
      if (run.isEmpty) return;
      body.write(
        '<w:r><w:rPr><w:rFonts w:ascii="$family" w:hAnsi="$family" w:cs="$family"/><w:sz w:val="22"/><w:szCs w:val="22"/></w:rPr><w:t xml:space="preserve">${_xml(run.toString())}</w:t></w:r>',
      );
      run = StringBuffer();
    }

    for (final rune in line.runes) {
      final next = _font(rune);
      if (family != next) {
        flush();
        family = next;
      }
      run.writeCharCode(rune);
    }
    flush();
    body.write('</w:p>');
  }
  final imageRelationships = StringBuffer();
  var photoId = 0;
  for (final n in notes) {
    for (final photo in n.photos) {
      final bytes = await _photoBytes(photo.path);
      final dims = ByteData.sublistView(bytes);
      final w = dims.getUint32(16), h = dims.getUint32(20);
      final scale = [
        9525.0,
        5800000 / w,
        7800000 / h,
      ].reduce((a, b) => a < b ? a : b);
      final cx = (w * scale).round(), cy = (h * scale).round();
      photoId++;
      final id = 'photo$photoId';
      add('word/media/$id.png', bytes);
      imageRelationships.write(
        '<Relationship Id="$id" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/image" Target="media/$id.png"/>',
      );
      body.write(
        '<w:p><w:r><w:br w:type="page"/></w:r></w:p><w:p><w:r><w:t>${_xml('${n.type} - ${DateFormat('d MMM yyyy, h:mm a').format(n.createdAt)} | Photo $photoId')}</w:t></w:r></w:p>',
      );
      body.write(
        '<w:p><w:r><w:drawing><wp:inline distT="0" distB="0" distL="0" distR="0"><wp:extent cx="$cx" cy="$cy"/><wp:docPr id="$photoId" name="Photo $photoId"/><a:graphic><a:graphicData uri="http://schemas.openxmlformats.org/drawingml/2006/picture"><pic:pic><pic:nvPicPr><pic:cNvPr id="$photoId" name="Photo $photoId"/><pic:cNvPicPr/></pic:nvPicPr><pic:blipFill><a:blip r:embed="$id"/><a:stretch><a:fillRect/></a:stretch></pic:blipFill><pic:spPr><a:xfrm><a:off x="0" y="0"/><a:ext cx="$cx" cy="$cy"/></a:xfrm><a:prstGeom prst="rect"><a:avLst/></a:prstGeom></pic:spPr></pic:pic></a:graphicData></a:graphic></wp:inline></w:drawing></w:r></w:p>',
      );
      if (photo.caption.isNotEmpty)
        body.write('<w:p><w:r><w:t>${_xml(photo.caption)}</w:t></w:r></w:p>');
    }
  }
  text(
    '[Content_Types].xml',
    '<?xml version="1.0" encoding="UTF-8"?><Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"><Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/><Default Extension="xml" ContentType="application/xml"/><Default Extension="png" ContentType="image/png"/><Default Extension="odttf" ContentType="application/vnd.openxmlformats-officedocument.obfuscatedFont"/><Override PartName="/word/document.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml"/><Override PartName="/word/fontTable.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.fontTable+xml"/></Types>',
  );
  text(
    '_rels/.rels',
    '<?xml version="1.0"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="word/document.xml"/></Relationships>',
  );
  text(
    'word/document.xml',
    '<?xml version="1.0" encoding="UTF-8"?><w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships" xmlns:wp="http://schemas.openxmlformats.org/drawingml/2006/wordprocessingDrawing" xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main" xmlns:pic="http://schemas.openxmlformats.org/drawingml/2006/picture"><w:body>$body<w:sectPr><w:pgSz w:w="11906" w:h="16838"/><w:pgMar w:top="1134" w:right="1134" w:bottom="1134" w:left="1134"/></w:sectPr></w:body></w:document>',
  );
  text(
    'word/_rels/document.xml.rels',
    '<?xml version="1.0"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="fonts" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/fontTable" Target="fontTable.xml"/>$imageRelationships</Relationships>',
  );
  const fonts = [
    'NotoSans-Regular.ttf',
    'NotoSansTelugu-Regular.ttf',
    'NotoSansDevanagari-Regular.ttf',
  ];
  const families = ['Noto Sans', 'Noto Sans Telugu', 'Noto Sans Devanagari'];
  // OOXML GUID obfuscation, fixed non-secret identity shared by these font parts.
  const key = '00112233-4455-6677-8899-AABBCCDDEEFF';
  final keyBytes = [
    for (var i = 0; i < 32; i += 2)
      int.parse(key.replaceAll('-', '').substring(i, i + 2), radix: 16),
  ].reversed.toList();
  final fontTable = StringBuffer();
  final rels = StringBuffer();
  for (var i = 0; i < fonts.length; i++) {
    final data = await rootBundle.load('assets/fonts/${fonts[i]}');
    final bytes = Uint8List.fromList(
      data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes),
    );
    for (var j = 0; j < 32; j++) {
      bytes[j] ^= keyBytes[j % 16];
    }
    add('word/fonts/font$i.odttf', bytes);
    fontTable.write(
      '<w:font w:name="${families[i]}"><w:embedRegular r:id="f$i" w:fontKey="{$key}"/></w:font>',
    );
    rels.write(
      '<Relationship Id="f$i" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/font" Target="fonts/font$i.odttf"/>',
    );
  }
  text(
    'word/fontTable.xml',
    '<?xml version="1.0"?><w:fonts xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">$fontTable</w:fonts>',
  );
  text(
    'word/_rels/fontTable.xml.rels',
    '<?xml version="1.0"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">$rels</Relationships>',
  );
  return Uint8List.fromList(ZipEncoder().encode(archive));
}

Future<List<File>> createNoteExport(
  List<Note> notes,
  NoteExportFormat format,
  Directory directory,
) async {
  if (notes.isEmpty) throw StateError('There are no notes to export.');
  if (format == NoteExportFormat.audio) {
    final files = notes
        .where(audioAvailable)
        .map((n) => File(n.audioPath))
        .toList();
    if (files.length != notes.length)
      throw StateError(
        'Some recordings are missing. Export the available notes separately.',
      );
    return files;
  }
  final extension = format == NoteExportFormat.backup ? 'zip' : format.name;
  final title = notes.length == 1
      ? '${notes.first.type}-${DateFormat('yyyyMMdd-HHmm').format(notes.first.createdAt)}'
      : 'Field-Notes-${notes.length}-notes';
  final safeTitle = title.replaceAll(RegExp(r'[^A-Za-z0-9_-]'), '-');
  final file = File(
    '${directory.path}/$safeTitle-${DateTime.now().microsecondsSinceEpoch}.$extension',
  );
  if (format == NoteExportFormat.backup) {
    await exportNotes(notes, file);
  }
  if (format == NoteExportFormat.txt) {
    await file.writeAsString(notesText(notes), encoding: utf8, flush: true);
  }
  if (format == NoteExportFormat.docx) {
    await file.writeAsBytes(await notesDocx(notes), flush: true);
  }
  if (format == NoteExportFormat.pdf) {
    // Native Android StaticLayout applies Indic shaping and embeds bundled fonts.
    await _checkPhotoExportSize(notes);
    final photos = <Map<String, String>>[];
    for (final n in notes) {
      for (final p in n.photos) {
        await _photoBytes(p.path);
        photos.add({
          'path': p.path,
          'label':
              '${n.type} - ${DateFormat('d MMM yyyy, h:mm a').format(n.createdAt)} | Photo ${photos.length + 1}',
          'caption': p.caption,
        });
      }
    }
    try {
      await const MethodChannel('ai.arena.fieldnotes/documents')
          .invokeMethod('writePdf', {
            'path': file.path,
            'text': notesText(notes, imagesEmbedded: true),
            'photos': photos,
          });
    } on MissingPluginException {
      throw StateError(
        'PDF export is not available in this installation. Your notes are unchanged. Use text or Word for now.',
      );
    } on PlatformException catch (e) {
      throw StateError(
        'Could not create PDF (${e.code}). Your notes are unchanged. Try text or Word; include this code if you report it.',
      );
    }
    if (!await file.exists() || await file.length() == 0)
      throw StateError('PDF could not be created.');
  }
  return [file];
}

Future<Uint8List> _photoBytes(String path) async {
  final f = File(path);
  if (!await f.exists() || await f.length() > 25 * 1024 * 1024)
    throw StateError(
      'A saved photo is missing or unreadable. Nothing was exported. Restore or remove it, then try again.',
    );
  final b = await f.readAsBytes();
  if (b.length < 24 || !_isPng(b))
    throw StateError('Saved photo is not a supported PNG.');
  final d = ByteData.sublistView(b);
  if (d.getUint32(16) < 1 ||
      d.getUint32(20) < 1 ||
      d.getUint32(16) > 2048 ||
      d.getUint32(20) > 2048)
    throw StateError('Invalid photo dimensions.');
  return b;
}

bool _isPng(List<int> b) {
  const signature = [137, 80, 78, 71, 13, 10, 26, 10];
  for (var i = 0; i < 8; i++) {
    if (b[i] != signature[i]) return false;
  }
  return true;
}

Future<void> _checkPhotoExportSize(List<Note> notes) async {
  var count = 0, bytes = 0;
  for (final n in notes) {
    for (final p in n.photos) {
      count++;
      final f = File(p.path);
      if (!await f.exists())
        throw StateError(
          'A saved photo is missing. Restore or remove it, then export again.',
        );
      bytes += await f.length();
    }
  }
  if (count > 100 || bytes > 150 * 1024 * 1024)
    throw StateError(
      'Too many photos for one document. Export fewer notes at a time (up to 100 photos and 150 MB).',
    );
}
