import 'dart:convert';
import 'dart:io';

const notesConsentVersion = 'notes-text-cloudflare-2026-11-14-v1';

class NotesDraft {
  NotesDraft(this.data);
  final Map<String, dynamic> data;
  String get title => data['title'] as String;
  List<Map<String, dynamic>> items(String group) =>
      (data[group] as List).cast<Map<String, dynamic>>();
  String section(String group) => items(group)
      .map(
        (x) =>
            '• ${x['text']}${group == 'follow_ups' ? ' (suggested, not agreed)' : ''}',
      )
      .join('\n');
  String get evidence =>
      ['findings', 'observations', 'follow_ups', 'uncertainties']
          .expand(items)
          .map(
            (x) => '${x['text']}\nSource: ${(x['quotes'] as List).join(' | ')}',
          )
          .join('\n\n');
  static NotesDraft parse(Map<String, dynamic> data, String transcript) {
    if (data['title'] is! String ||
        (data['title'] as String).isEmpty ||
        (data['title'] as String).length > 120)
      throw StateError('Invalid notes draft.');
    for (final k in [
      'findings',
      'observations',
      'follow_ups',
      'uncertainties',
    ]) {
      if (data[k] is! List || (data[k] as List).length > 3)
        throw StateError('Invalid notes draft.');
      for (final v in data[k] as List) {
        if (v is! Map ||
            v['text'] is! String ||
            (v['text'] as String).length > 650 ||
            v['quotes'] is! List ||
            (v['quotes'] as List).isEmpty ||
            !(v['quotes'] as List).every(
              (q) =>
                  q is String && q.trim().length >= 8 && transcript.contains(q),
            ) ||
            (k == 'follow_ups' && v['status'] != 'suggested'))
          throw StateError('Draft evidence does not match this transcript.');
      }
      data[k] = (data[k] as List)
          .map((x) => Map<String, dynamic>.from(x as Map))
          .toList();
    }
    return NotesDraft(data);
  }
}

Future<NotesDraft> requestNotesDraft(
  String endpoint,
  String token,
  String text,
) async {
  if (notesSourceSections(text).length > 1)
    throw StateError(
      'This section exceeds the safe notes context limit. Nothing was uploaded.',
    );
  final c = HttpClient();
  try {
    final r = await c.postUrl(Uri.parse('$endpoint/v1/notes/draft'));
    r.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
    r.headers.set(HttpHeaders.contentTypeHeader, 'application/json');
    r.headers.set('X-Notes-Consent', notesConsentVersion);
    r.add(utf8.encode(jsonEncode({'text': text})));
    final response = await r.close().timeout(const Duration(seconds: 90));
    final b = await response.fold<List<int>>([], (a, b) {
      if (a.length + b.length > 24000)
        throw StateError('Draft reply was too large.');
      return a..addAll(b);
    });
    final data = jsonDecode(utf8.decode(b)) as Map<String, dynamic>;
    if (response.statusCode != 200 || data['status'] != 'done')
      throw StateError(
        data['error'] is String
            ? data['error'] as String
            : 'Notes draft unavailable. Existing notes are unchanged.',
      );
    return NotesDraft.parse(
      Map<String, dynamic>.from(data['draft'] as Map),
      text,
    );
  } finally {
    c.close(force: true);
  }
}

/// Lossless code-point chunks. Joining them recovers the exact saved transcript.
int notesSectionInputBytes(String text) {
  final runes = text.runes.toList();
  final sources = <Map<String, String>>[];
  for (var i = 0; i < runes.length; i += 600)
    sources.add({
      'id': 'S${sources.length + 1}',
      'text': String.fromCharCodes(
        runes.sublist(i, (i + 600).clamp(0, runes.length)),
      ),
    });
  return utf8
      .encode(jsonEncode({'transcript_sources': sources}).replaceAll(' ', '▁'))
      .length;
}

List<String> notesSourceSections(String text, {int maxBytes = 140000}) {
  if (maxBytes < 150) throw ArgumentError('Section byte limit is too small.');
  if (text.isEmpty) return [];
  if (notesSectionInputBytes(text) <= maxBytes) return [text];
  final points = text.runes.toList();
  final sections = <String>[];
  var start = 0;
  while (start < points.length) {
    var low = start + 1, high = points.length, best = start;
    while (low <= high) {
      final mid = (low + high) ~/ 2;
      final s = String.fromCharCodes(points.sublist(start, mid));
      if (notesSectionInputBytes(s) <= maxBytes) {
        best = mid;
        low = mid + 1;
      } else {
        high = mid - 1;
      }
    }
    if (best == start) throw StateError('Cannot split transcript safely.');
    sections.add(String.fromCharCodes(points.sublist(start, best)));
    start = best;
  }
  return sections;
}

NotesDraft combineNotesSections(List<NotesDraft> drafts) {
  if (drafts.isEmpty) throw StateError('No complete notes sections.');
  final out = <String, dynamic>{'title': drafts.first.title};
  for (final group in [
    'findings',
    'observations',
    'follow_ups',
    'uncertainties',
  ])
    out[group] = [
      for (var i = 0; i < drafts.length; i++)
        for (final item in drafts[i].items(group))
          {
            ...item,
            'text':
                '${drafts.length > 1 ? '[Section ${i + 1}/${drafts.length}] ' : ''}${item['text']}',
          },
    ];
  return NotesDraft(out);
}

/// Reuse only source-bound, valid completed sections. Corrupt progress is ignored.
List<dynamic> readNotesProgress(
  String encoded,
  String hash,
  List<String> sections,
) {
  try {
    final old = jsonDecode(encoded) as Map<String, dynamic>;
    final drafts = old['drafts'];
    if (old['hash'] != hash ||
        old['total'] != sections.length ||
        drafts is! List ||
        drafts.length > sections.length)
      return [];
    for (var i = 0; i < drafts.length; i++) {
      NotesDraft.parse(
        Map<String, dynamic>.from(drafts[i] as Map),
        sections[i],
      );
    }
    return List<dynamic>.from(drafts);
  } catch (_) {
    return [];
  }
}
