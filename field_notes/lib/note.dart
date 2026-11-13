import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

/// One field note: the audio plus everything derived from it.
///
/// Transcript bookkeeping: [originalTranscript] is the raw on-device
/// transcription, kept verbatim so corrections never destroy the source.
/// [transcript] is the current text the user sees, shares and exports -
/// equal to the original until the user edits it in the review screen.
/// [details] is anything the user added by hand ("also ordered 2 bags of
/// urea"). [reviewed] is set when the user confirms the note in the review
/// screen.
class Note {
  final String id;
  final DateTime createdAt;
  String type; // 'Field Visit' for now; Meeting mode comes later
  String audioPath;
  int durationSec;
  String transcript;
  String originalTranscript;
  String details;

  /// One or two lines the transcription service wrote about this visit
  /// (what was seen, what needs doing). A reading aid for the list and the
  /// review screen - the full transcript is always kept verbatim. Empty
  /// when no summary exists yet.
  String summary;
  bool? speakersSeparated;
  String transcriptionEngine;
  bool reviewed;
  bool recovered; // true when rebuilt from an interrupted recording

  /// A user-set reminder for this note, local wall-clock. Null when unset.
  /// The scheduled OS notification carries the same instant; both are
  /// cleared together when the user cancels the reminder.
  DateTime? reminderAt;

  Note({
    required this.id,
    required this.createdAt,
    required this.type,
    required this.audioPath,
    this.durationSec = 0,
    this.transcript = '',
    this.originalTranscript = '',
    this.details = '',
    this.summary = '',
    this.speakersSeparated,
    this.transcriptionEngine = '',
    this.reviewed = false,
    this.recovered = false,
    this.reminderAt,
  });

  /// True once the user changed the transcribed text. The original stays in
  /// [originalTranscript] and can be viewed from the review screen.
  bool get isEdited =>
      originalTranscript.isNotEmpty && transcript != originalTranscript;

  Map<String, dynamic> toJson() => {
    'id': id,
    'createdAt': createdAt.toIso8601String(),
    'type': type,
    'audioPath': audioPath,
    'durationSec': durationSec,
    'transcript': transcript,
    'originalTranscript': originalTranscript,
    'details': details,
    'summary': summary,
    'speakersSeparated': speakersSeparated,
    'transcriptionEngine': transcriptionEngine,
    'reviewed': reviewed,
    'recovered': recovered,
    if (reminderAt != null) 'reminderAt': reminderAt!.toIso8601String(),
  };

  static Note fromJson(Map<String, dynamic> j) => Note(
    id: j['id'] as String,
    createdAt: DateTime.parse(j['createdAt'] as String),
    type: j['type'] as String? ?? 'Field Visit',
    audioPath: j['audioPath'] as String? ?? '',
    durationSec: (j['durationSec'] as num?)?.toInt() ?? 0,
    transcript: j['transcript'] as String? ?? '',
    originalTranscript: j['originalTranscript'] as String? ?? '',
    details: j['details'] as String? ?? '',
    summary: j['summary'] as String? ?? '',
    speakersSeparated: j['speakersSeparated'] as bool?,
    transcriptionEngine: j['transcriptionEngine'] as String? ?? '',
    reviewed: j['reviewed'] as bool? ?? false,
    recovered: j['recovered'] as bool? ?? false,
    reminderAt: j['reminderAt'] == null
        ? null
        : DateTime.tryParse(j['reminderAt'] as String),
  );
}

/// True when the note's audio file is still on disk. Sharing without this
/// check fails silently in the share sheet.
bool audioAvailable(Note n) {
  if (n.audioPath.isEmpty) return false;
  final f = File(n.audioPath);
  return f.existsSync() && f.lengthSync() > 0;
}

class NoteStore {
  NoteStore({Directory? dir, this.fileName = 'notes.json'}) : _dir = dir;
  final String fileName;
  Future<void> _saveTail = Future.value();

  final Directory? _dir;

  Future<File> _file() async {
    final dir = _dir ?? await getApplicationDocumentsDirectory();
    return File('${dir.path}/$fileName');
  }

  Future<List<Note>> load() async {
    try {
      final f = await _file();
      if (!await f.exists()) return [];
      final list = jsonDecode(await f.readAsString()) as List;
      return list.map((e) => Note.fromJson(e as Map<String, dynamic>)).toList();
    } catch (_) {
      return [];
    }
  }

  /// Atomic write: a crash mid-write leaves the previous notes.json intact.
  /// Throws when saving fails so the caller can tell the user.
  Future<void> save(List<Note> notes) {
    final snapshot = jsonEncode(notes.map((n) => n.toJson()).toList());
    final work = _saveTail.catchError((Object _) {}).then((_) async {
      final f = await _file();
      final tmp = File('${f.path}.tmp');
      await tmp.writeAsString(snapshot, flush: true);
      await tmp.rename(f.path);
    });
    _saveTail = work;
    return work;
  }
}
