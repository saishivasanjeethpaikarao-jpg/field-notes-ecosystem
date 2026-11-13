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
String notesText(List<Note> notes) {
  final out = StringBuffer('FIELD NOTES\n${notes.length} note(s)\n\n');
  for (final n in notes) {
    out.writeln(
      '${n.type} | ${DateFormat('d MMM yyyy, h:mm a').format(n.createdAt)} (${n.createdAt.isUtc ? 'UTC' : 'device local time'})',
    );
    out.writeln(
      'Duration: ${n.durationSec} seconds | ${n.reviewed ? "Reviewed" : "Not reviewed"}',
    );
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
    if (n.speakersSeparated == false)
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
  final archive = Archive();
  void add(String name, List<int> bytes) =>
      archive.addFile(ArchiveFile(name, bytes.length, bytes));
  void text(String name, String value) => add(name, utf8.encode(value));
  final body = StringBuffer();
  for (final line in notesText(notes).split('\n')) {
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
  text(
    '[Content_Types].xml',
    '<?xml version="1.0" encoding="UTF-8"?><Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"><Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/><Default Extension="xml" ContentType="application/xml"/><Default Extension="odttf" ContentType="application/vnd.openxmlformats-officedocument.obfuscatedFont"/><Override PartName="/word/document.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml"/><Override PartName="/word/fontTable.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.fontTable+xml"/></Types>',
  );
  text(
    '_rels/.rels',
    '<?xml version="1.0"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="word/document.xml"/></Relationships>',
  );
  text(
    'word/document.xml',
    '<?xml version="1.0" encoding="UTF-8"?><w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main"><w:body>$body<w:sectPr><w:pgSz w:w="11906" w:h="16838"/><w:pgMar w:top="1134" w:right="1134" w:bottom="1134" w:left="1134"/></w:sectPr></w:body></w:document>',
  );
  text(
    'word/_rels/document.xml.rels',
    '<?xml version="1.0"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="fonts" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/fontTable" Target="fontTable.xml"/></Relationships>',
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
    await const MethodChannel(
      'ai.arena.fieldnotes/documents',
    ).invokeMethod('writePdf', {'path': file.path, 'text': notesText(notes)});
    if (!await file.exists() || await file.length() == 0)
      throw StateError('PDF could not be created.');
  }
  return [file];
}
