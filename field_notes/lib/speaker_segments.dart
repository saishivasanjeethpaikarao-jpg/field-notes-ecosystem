import 'dart:math';

class SpeakerSpan {
  const SpeakerSpan({
    required this.start,
    required this.end,
    required this.speaker,
    this.overlap = false,
  });
  final double start, end;

  /// null means uncertain or overlapping, never guessed from transcript text.
  final int? speaker;
  final bool overlap;
  String get label => overlap
      ? 'Overlapping voices'
      : speaker == null
      ? 'Speaker uncertain'
      : 'Person $speaker';
  static SpeakerSpan? safeParse(Object? value) {
    try {
      final s = SpeakerSpan.fromJson(Map<String, dynamic>.from(value as Map));
      return s.start.isFinite &&
              s.end.isFinite &&
              s.start >= 0 &&
              s.end > s.start &&
              (s.speaker == null || s.speaker! >= 1)
          ? s
          : null;
    } catch (_) {
      return null;
    }
  }

  Map<String, dynamic> toJson() => {
    'start': start,
    'end': end,
    'speaker': speaker,
    'overlap': overlap,
  };
  factory SpeakerSpan.fromJson(Map<String, dynamic> j) => SpeakerSpan(
    start: (j['start'] as num).toDouble(),
    end: (j['end'] as num).toDouble(),
    speaker: j['speaker'] as int?,
    overlap: j['overlap'] == true,
  );
}

/// Anonymous, per-recording acoustic references. Never a named identity or
/// shared/cross-recording profile. Checkpoints are local and removed on finish.
class VoiceBank {
  VoiceBank({List<List<double>>? references}) : references = references ?? [];
  final List<List<double>> references;
  static List<double>? normalized(List<double> v) {
    if (v.isEmpty || v.any((x) => !x.isFinite)) return null;
    final norm = sqrt(v.fold<double>(0, (s, x) => s + x * x));
    return norm < 1e-8 ? null : v.map((x) => x / norm).toList();
  }

  int? matchOrAdd(List<double> embedding) {
    final v = normalized(embedding);
    if (v == null) return null;
    if (references.isEmpty) {
      references.add(v);
      return 1;
    }
    if (references.first.length != v.length) return null;
    final scores = [
      for (var i = 0; i < references.length; i++)
        (
          id: i + 1,
          score: List.generate(
            v.length,
            (j) => v[j] * references[i][j],
          ).fold<double>(0, (a, b) => a + b),
        ),
    ]..sort((a, b) => b.score.compareTo(a.score));
    final best = scores.first,
        second = scores.length > 1 ? scores[1].score : -1.0;
    if (best.score >= .75 && best.score - second >= .10) return best.id;
    // Don't turn an ambiguous match into a new person or silently merge it.
    if (best.score > .45) return null;
    references.add(v);
    return references.length;
  }
}

class TimedWords {
  const TimedWords(this.start, this.end, this.text);
  final double start, end;
  final String text;
}

List<TimedWords> parseWhisperVtt(String vtt) {
  double? stamp(String value) {
    final p = value.trim().split(':');
    if (p.length != 3) return null;
    final h = int.tryParse(p[0]),
        m = int.tryParse(p[1]),
        s = double.tryParse(p[2]);
    if (h == null ||
        m == null ||
        s == null ||
        h < 0 ||
        m < 0 ||
        m >= 60 ||
        s < 0 ||
        s >= 60)
      return null;
    return h * 3600 + m * 60 + s;
  }

  final cues = <TimedWords>[];
  final lines = vtt.replaceAll('\r', '').split('\n');
  for (var i = 0; i < lines.length; i++) {
    if (!lines[i].contains('-->')) continue;
    final parts = lines[i].split('-->');
    if (parts.length != 2) continue;
    final a = stamp(parts[0]), b = stamp(parts[1].trim().split(' ').first);
    if (a == null || b == null || b <= a) continue;
    final text = <String>[];
    while (++i < lines.length && lines[i].trim().isNotEmpty) {
      text.add(lines[i]);
    }
    if (text.isNotEmpty) cues.add(TimedWords(a, b, text.join('\n')));
  }
  return cues;
}

/// Only show a parallel labelled transcript when timed text matches the exact
/// saved original (ignoring whitespace). Never rewrite or diarize from words.
List<({String label, double start, double end, String text})>?
conversationTurns(String original, String vtt, List<SpeakerSpan> spans) {
  final cues = parseWhisperVtt(vtt);
  String compact(String s) => s.replaceAll(RegExp(r'\s+'), '');
  if (cues.isEmpty ||
      compact(cues.map((x) => x.text).join()) != compact(original))
    return null;
  final out = <({String label, double start, double end, String text})>[];
  for (final cue in cues) {
    final active = spans
        .where((s) => s.end > cue.start && s.start < cue.end)
        .toList();
    final persons = active.map((s) => s.speaker).toSet();
    var label = 'Speaker uncertain';
    if (active.any((s) => s.overlap))
      label = 'Overlapping voices';
    else if (persons.length == 1 && !persons.contains(null)) {
      // Require nearly complete coverage by this voice, not a small midpoint hit.
      final intervals =
          active
              .map((s) => (a: max(s.start, cue.start), b: min(s.end, cue.end)))
              .toList()
            ..sort((a, b) => a.a.compareTo(b.a));
      var covered = 0.0, last = cue.start;
      for (final p in intervals) {
        covered += max(0.0, p.b - max(last, p.a));
        last = max(last, p.b);
      }
      if (covered / (cue.end - cue.start) >= .90)
        label = 'Person ${persons.single}';
    }
    out.add((label: label, start: cue.start, end: cue.end, text: cue.text));
  }
  return out;
}

/// Plain-text exports use the same guarded conversation as the note screen.
String? labelTimedTranscript(
  String original,
  String vtt,
  List<SpeakerSpan> spans,
) {
  final turns = conversationTurns(original, vtt, spans);
  return turns
      ?.map((t) => '${t.label} [${t.start.toStringAsFixed(1)}s]: ${t.text}')
      .join('\n\n');
}
