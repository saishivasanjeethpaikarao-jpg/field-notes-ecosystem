// Inactive preparation. This manifest has no network calls and is not yet
// connected to production. Persist it before dispatch, then pin that run's
// provider, consent and language across restarts and changes of defaults.
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'cloud_audio_segments.dart';

enum SegmentState { ready, sending, unknown, complete, paused, canceled }

class SpeechSegmentJob {
  SpeechSegmentJob({
    required this.key,
    required this.startFrame,
    required this.endFrame,
    this.state = SegmentState.ready,
    this.text = '',
  });
  final String key;
  final int startFrame;
  final int endFrame;
  SegmentState state;
  String text;
  Map<String, dynamic> toJson() => {
    'key': key,
    'startFrame': startFrame,
    'endFrame': endFrame,
    'state': state.name,
    'text': text,
  };
  static SpeechSegmentJob fromJson(Map<String, dynamic> j) => SpeechSegmentJob(
    key: j['key'] as String,
    startFrame: j['startFrame'] as int,
    endFrame: j['endFrame'] as int,
    state: SegmentState.values.byName(j['state'] as String),
    text: j['text'] as String,
  );
}

class CloudSpeechJob {
  CloudSpeechJob._({
    required this.noteId,
    required this.provider,
    required this.consentVersion,
    required this.language,
    required this.sourceSha256,
    required this.segments,
  });
  final String noteId;
  final String provider;
  final String consentVersion;
  final String language;
  final String sourceSha256;
  final List<SpeechSegmentJob> segments;

  factory CloudSpeechJob.create({
    required String noteId,
    required String consentVersion,
    required String language,
    required String sourceSha256,
    required List<AudioSegment> plan,
  }) {
    if (consentVersion.isEmpty ||
        !RegExp(r'^[a-f0-9]{64}$').hasMatch(sourceSha256) ||
        plan.isEmpty ||
        !['auto', 'te', 'hi', 'en'].contains(language)) {
      throw const FormatException(
        'Invalid speech job consent, source or language.',
      );
    }
    final run =
        '${DateTime.now().microsecondsSinceEpoch}-${Random.secure().nextInt(1 << 32).toRadixString(16)}';
    return CloudSpeechJob._(
      noteId: noteId,
      provider: 'gemini-3.5-transcribe',
      consentVersion: consentVersion,
      language: language,
      sourceSha256: sourceSha256,
      segments: plan
          .map(
            (p) => SpeechSegmentJob(
              key: 'speech-$run-${p.index}',
              startFrame: p.startFrame,
              endFrame: p.endFrame,
            ),
          )
          .toList(),
    );
  }
  bool get completed => segments.every((s) => s.state == SegmentState.complete);
  int get completedCount =>
      segments.where((s) => s.state == SegmentState.complete).length;
  SpeechSegmentJob? get nextReady {
    // Unknown sent outcome is a hard pause, never an automatic re-inference.
    if (segments.any(
      (s) => s.state == SegmentState.unknown || s.state == SegmentState.sending,
    ))
      return null;
    for (final s in segments) {
      if (s.state == SegmentState.ready) return s;
    }
    return null;
  }

  void markSending(String key) {
    final s = segments.singleWhere((s) => s.key == key);
    if (nextReady != s) throw StateError('Segment is not ready to send.');
    s.state = SegmentState.sending;
  }

  void markComplete(String key, String text) {
    final s = segments.singleWhere((s) => s.key == key);
    if (![SegmentState.sending, SegmentState.unknown].contains(s.state) ||
        text.trim().isEmpty) {
      throw StateError(
        'A completed result needs nonempty speech text and an existing sent job.',
      );
    }
    s.text = text;
    s.state = SegmentState.complete;
  }

  void recoverAfterRestart() {
    for (final s in segments) {
      if (s.state == SegmentState.sending) s.state = SegmentState.unknown;
    }
  }

  void pauseUnsent() {
    for (final s in segments) {
      if (s.state == SegmentState.ready) s.state = SegmentState.paused;
    }
  }

  void resumeUnsent() {
    for (final s in segments) {
      if (s.state == SegmentState.paused) s.state = SegmentState.ready;
    }
  }

  void cancelUnsent() {
    for (final s in segments) {
      if (s.state == SegmentState.ready || s.state == SegmentState.paused)
        s.state = SegmentState.canceled;
    }
  }

  Map<String, dynamic> toJson() => {
    'version': 1,
    'noteId': noteId,
    'provider': provider,
    'consentVersion': consentVersion,
    'language': language,
    'sourceSha256': sourceSha256,
    'segments': segments.map((s) => s.toJson()).toList(),
  };
  static CloudSpeechJob fromJson(Map<String, dynamic> j) {
    if (j['version'] != 1 || j['provider'] != 'gemini-3.5-transcribe') {
      throw const FormatException(
        'Unsupported speech job version or provider.',
      );
    }
    final job = CloudSpeechJob._(
      noteId: j['noteId'] as String,
      provider: j['provider'] as String,
      consentVersion: j['consentVersion'] as String,
      language: j['language'] as String,
      sourceSha256: j['sourceSha256'] as String,
      segments: (j['segments'] as List)
          .map((s) => SpeechSegmentJob.fromJson(Map<String, dynamic>.from(s)))
          .toList(),
    );
    if (job.segments.isEmpty ||
        job.consentVersion.isEmpty ||
        !RegExp(r'^[a-f0-9]{64}$').hasMatch(job.sourceSha256) ||
        !['auto', 'te', 'hi', 'en'].contains(job.language) ||
        job.segments.map((s) => s.key).toSet().length != job.segments.length ||
        job.segments.any(
          (s) =>
              s.startFrame < 0 ||
              s.endFrame <= s.startFrame ||
              s.endFrame - s.startFrame > 4800000,
        )) {
      throw const FormatException('Invalid speech job manifest.');
    }
    if (job.segments.first.startFrame != 0 ||
        job.segments.any(
          (s) =>
              !RegExp(r'^[A-Za-z0-9_-]{1,80}$').hasMatch(s.key) ||
              (s.state == SegmentState.complete && s.text.trim().isEmpty),
        )) {
      throw const FormatException('Invalid speech segment identity or result.');
    }
    for (var i = 1; i < job.segments.length; i++) {
      if (job.segments[i].startFrame != job.segments[i - 1].endFrame - 32000) {
        throw const FormatException('Missing or misordered audio segment.');
      }
    }
    return job;
  }
}

class CloudSpeechJobStore {
  CloudSpeechJobStore(this.file);
  final File file;
  Future<void> _tail = Future.value();
  Future<void> save(List<CloudSpeechJob> jobs) {
    // Snapshot before queuing so later UI mutation cannot change this write.
    final body = jsonEncode(jobs.map((j) => j.toJson()).toList());
    final work = _tail.catchError((_) {}).then((_) async {
      final temp = File('${file.path}.tmp');
      await temp.writeAsString(body, flush: true);
      await temp.rename(file.path);
    });
    _tail = work;
    return work;
  }

  Future<List<CloudSpeechJob>> load() async {
    await _tail.catchError((_) {});
    if (!await file.exists()) return [];
    // Corruption is explicit. Never silently turn pending work into an empty list.
    final data = jsonDecode(await file.readAsString()) as List;
    return data
        .map((j) => CloudSpeechJob.fromJson(Map<String, dynamic>.from(j)))
        .toList();
  }
}
