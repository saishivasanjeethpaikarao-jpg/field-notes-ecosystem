import 'field_context.dart';
import 'speaker_segments.dart';
export 'speaker_segments.dart';
export 'field_context.dart';

import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:path_provider/path_provider.dart';

/// One field note: the audio plus everything derived from it.
///
/// Transcript bookkeeping: [originalTranscript] is the latest raw speech
/// result, kept verbatim while editing. Earlier runs stay in history.
/// [transcript] is the current text the user sees, shares and exports -
/// equal to the original until the user edits it in the review screen.
/// [details] is anything the user added by hand ("also ordered 2 bags of
/// urea"). [reviewed] is set when the user confirms the note in the review
/// screen.
class Note {
  List<SpeakerSpan> speakerSpans;
  String timedTranscript;
  String speakerAnalysisVersion;
  List<NotePhoto> photos;
  FieldLocation? location;
  String placeLabel;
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
  String noteTitle, findings, observations, followUps;
  bool notesDraft;
  String notesOrigin, notesEvidence, notesProgress;

  /// Historical AI drafts retained when a deliberate new transcription runs.
  /// Never used as the current transcript's summary or as a calendar fact.
  List<String> previousGeneratedSummaries;
  String transcriptionProvider;
  String transcriptionLanguage;
  List<String> previousTranscripts;

  /// Persisted before upload so automatic retries keep the same server job.
  /// A deliberate new run gets a new key, not a stale cached transcript.
  String speechRequestId;
  String speechRequestLanguage;
  String speechJobProvider;
  bool speechJobCanceled;
  String speechProgress;
  String speechPartialTranscript;
  bool? speakersSeparated;
  String transcriptionEngine;
  bool reviewed;
  bool recovered; // true when rebuilt from an interrupted recording

  /// A user-set reminder for this note, local wall-clock. Null when unset.
  /// The scheduled OS notification carries the same instant; both are
  /// cleared together when the user cancels the reminder.
  DateTime? reminderAt;

  Note({
    List<SpeakerSpan>? speakerSpans,
    this.timedTranscript = '',
    this.speakerAnalysisVersion = '',
    List<NotePhoto>? photos,
    this.location,
    this.placeLabel = '',
    required this.id,
    required this.createdAt,
    required this.type,
    required this.audioPath,
    this.durationSec = 0,
    this.transcript = '',
    this.originalTranscript = '',
    this.details = '',
    this.summary = '',
    this.noteTitle = '',
    this.findings = '',
    this.observations = '',
    this.followUps = '',
    this.notesDraft = false,
    this.notesOrigin = '',
    this.notesEvidence = '',
    this.notesProgress = '',
    List<String>? previousGeneratedSummaries,
    this.transcriptionProvider = '',
    this.transcriptionLanguage = 'unknown',
    List<String>? previousTranscripts,
    this.speechRequestId = '',
    this.speechRequestLanguage = 'auto',
    this.speechJobProvider = '',
    this.speechJobCanceled = false,
    this.speechProgress = '',
    this.speechPartialTranscript = '',
    this.speakersSeparated,
    this.transcriptionEngine = '',
    this.reviewed = false,
    this.recovered = false,
    this.reminderAt,
  }) : speakerSpans = speakerSpans ?? [],
       photos = photos ?? [],
       previousGeneratedSummaries = previousGeneratedSummaries ?? [],
       previousTranscripts = previousTranscripts ?? [];

  void startSpeechRequest(String language) {
    speechRequestId =
        'speech-${DateTime.now().microsecondsSinceEpoch}-'
        '${Random.secure().nextInt(1 << 32).toRadixString(16)}';
    speechRequestLanguage = language;
  }

  /// True once the user changed the transcribed text. The original stays in
  /// [originalTranscript] and can be viewed from the review screen.
  bool get isEdited =>
      originalTranscript.isNotEmpty && transcript != originalTranscript;

  /// Applies a new speech result without carrying a stale AI draft forward.
  /// Historical drafts and original audio are retained, never auto-corrected.
  void applySpeechResult({
    required String text,
    required String engine,
    required String provider,
    String language = 'unknown',
    bool? speakers,
    String timing = '',
  }) {
    if (summary.isNotEmpty) {
      previousGeneratedSummaries.add(summary);
      summary = '';
    }
    for (final old in [originalTranscript, transcript]) {
      if (old.isNotEmpty && old != text && !previousTranscripts.contains(old))
        previousTranscripts.add(old);
    }
    timedTranscript = timing;
    transcript = text;
    originalTranscript = text;
    transcriptionEngine = engine;
    transcriptionProvider = provider;
    transcriptionLanguage = language;
    speakersSeparated = speakers;
    reviewed = false;
  }

  Map<String, dynamic> toJson() => {
    'speakerSpans': speakerSpans.map((s) => s.toJson()).toList(),
    'timedTranscript': timedTranscript,
    'speakerAnalysisVersion': speakerAnalysisVersion,
    'photos': photos.map((p) => p.toJson()).toList(),
    if (location != null) 'location': location!.toJson(),
    'placeLabel': placeLabel,
    'id': id,
    'createdAt': createdAt.toIso8601String(),
    'type': type,
    'audioPath': audioPath,
    'durationSec': durationSec,
    'transcript': transcript,
    'originalTranscript': originalTranscript,
    'details': details,
    'summary': summary,
    'noteTitle': noteTitle,
    'findings': findings,
    'observations': observations,
    'followUps': followUps,
    'notesDraft': notesDraft,
    'notesOrigin': notesOrigin,
    'notesEvidence': notesEvidence,
    'notesProgress': notesProgress,
    'previousGeneratedSummaries': previousGeneratedSummaries,
    'transcriptionProvider': transcriptionProvider,
    'transcriptionLanguage': transcriptionLanguage,
    'previousTranscripts': previousTranscripts,
    'speechRequestId': speechRequestId,
    'speechRequestLanguage': speechRequestLanguage,
    'speechJobProvider': speechJobProvider,
    'speechJobCanceled': speechJobCanceled,
    'speechProgress': speechProgress,
    'speechPartialTranscript': speechPartialTranscript,
    'speakersSeparated': speakersSeparated,
    'transcriptionEngine': transcriptionEngine,
    'reviewed': reviewed,
    'recovered': recovered,
    if (reminderAt != null) 'reminderAt': reminderAt!.toIso8601String(),
  };

  static Note fromJson(Map<String, dynamic> j) => Note(
    speakerSpans: (j['speakerSpans'] as List?)
        ?.map(SpeakerSpan.safeParse)
        .whereType<SpeakerSpan>()
        .toList(),
    timedTranscript: j['timedTranscript'] as String? ?? '',
    speakerAnalysisVersion: j['speakerAnalysisVersion'] as String? ?? '',
    photos: (j['photos'] as List?)
        ?.map(NotePhoto.fromJson)
        .whereType<NotePhoto>()
        .toList(),
    location: FieldLocation.fromJson(j['location']),
    placeLabel: j['placeLabel'] as String? ?? '',
    id: j['id'] as String,
    createdAt: DateTime.parse(j['createdAt'] as String),
    type: j['type'] as String? ?? 'Field Visit',
    audioPath: j['audioPath'] as String? ?? '',
    durationSec: (j['durationSec'] as num?)?.toInt() ?? 0,
    transcript: j['transcript'] as String? ?? '',
    originalTranscript: j['originalTranscript'] as String? ?? '',
    details: j['details'] as String? ?? '',
    summary: j['summary'] as String? ?? '',
    noteTitle: j['noteTitle'] as String? ?? '',
    findings: j['findings'] as String? ?? '',
    observations: j['observations'] as String? ?? '',
    followUps: j['followUps'] as String? ?? '',
    notesDraft: j['notesDraft'] == true,
    notesOrigin: j['notesOrigin'] as String? ?? '',
    notesEvidence: j['notesEvidence'] as String? ?? '',
    notesProgress: j['notesProgress'] as String? ?? '',
    previousGeneratedSummaries: (j['previousGeneratedSummaries'] as List?)
        ?.whereType<String>()
        .toList(),
    transcriptionProvider: j['transcriptionProvider'] as String? ?? '',
    transcriptionLanguage: j['transcriptionLanguage'] as String? ?? 'unknown',
    previousTranscripts: (j['previousTranscripts'] as List?)
        ?.whereType<String>()
        .toList(),
    speechRequestId: j['speechRequestId'] as String? ?? '',
    speechRequestLanguage: j['speechRequestLanguage'] as String? ?? 'auto',
    speechJobProvider: j['speechJobProvider'] as String? ?? '',
    speechJobCanceled: j['speechJobCanceled'] as bool? ?? false,
    speechProgress: j['speechProgress'] as String? ?? '',
    speechPartialTranscript: j['speechPartialTranscript'] as String? ?? '',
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
