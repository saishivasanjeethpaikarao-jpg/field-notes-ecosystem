import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:field_notes/notes_draft.dart';
import 'package:field_notes/note.dart';
import 'package:field_notes/pages/structured_notes_card.dart';

const source =
    'The farmer reported the pump stopped twice. No pesticide was recommended.';
Map<String, dynamic> fixture() => {
  'title': 'Visit notes',
  'findings': [
    {
      'text': 'No pesticide was recommended.',
      'quotes': ['No pesticide was recommended.'],
      'source_ids': ['S1'],
    },
  ],
  'observations': [
    {
      'text': 'The farmer reported pump interruptions.',
      'quotes': ['The farmer reported the pump stopped twice.'],
      'source_ids': ['S1'],
    },
  ],
  'follow_ups': [],
  'uncertainties': [],
};
void main() {
  test('source-quoted draft accepts actual output and rejects invented quotes or commitments', () {
    final f = fixture();
    final d = NotesDraft.parse(f, source);
    expect(d.section('findings'), contains('No pesticide'));
    expect(d.evidence, contains(source.split('.').first));
    final bad = fixture();
    (bad['findings'] as List).first['quotes'] = ['Made up recommendation'];
    expect(() => NotesDraft.parse(bad, source), throwsStateError);
    final agreed = fixture();
    agreed['follow_ups'] = [
      {
        'text': 'Visit Monday',
        'quotes': ['No pesticide was recommended.'],
        'status': 'agreed',
      },
    ];
    expect(() => NotesDraft.parse(agreed, source), throwsStateError);
  });
  testWidgets(
    'explicit consent, review discard preserves original; apply/save failure rolls back',
    (t) async {
      final n = Note(
        id: 'n',
        createdAt: DateTime(2026),
        type: 'Visit',
        audioPath: '',
        transcript: source,
        noteTitle: 'Existing',
        findings: 'Old finding',
      );
      var calls = 0;
      var fail = false;
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: StructuredNotesCard(
                note: n,
                onSaved: () async {
                  if (fail) throw StateError('fixture write failed');
                },
                onDraft: (text) async {
                  calls++;
                  expect(text, source);
                  return NotesDraft.parse(fixture(), source);
                },
              ),
            ),
          ),
        ),
      );
      await t.pumpAndSettle();
      await t.tap(find.text('Draft notes from transcript'));
      await t.pumpAndSettle();
      expect(calls, 0);
      expect(find.textContaining('not audio'), findsOneWidget);
      await t.tap(find.text('Cancel'));
      await t.pumpAndSettle();
      expect(calls, 0);
      await t.tap(find.text('Draft notes from transcript'));
      await t.pumpAndSettle();
      await t.tap(find.text('Send text and draft'));
      await t.pumpAndSettle();
      expect(calls, 1);
      expect(n.findings, 'Old finding');
      expect(find.text('Review AI draft'), findsOneWidget);
      await t.scrollUntilVisible(
        find.text('Keep existing notes'),
        120,
        scrollable: find.byType(Scrollable).last,
      );
      await Scrollable.ensureVisible(
        t.element(find.text('Keep existing notes')),
        alignment: 0.5,
      );
      await t.pumpAndSettle();
      await t.tap(find.text('Keep existing notes'));
      await t.pumpAndSettle();
      expect(n.noteTitle, 'Existing');
      expect(n.transcript, source);
      fail = true;
      await t.tap(find.text('Draft notes from transcript'));
      await t.pumpAndSettle();
      await t.tap(find.text('Send text and draft'));
      await t.pumpAndSettle();
      await t.scrollUntilVisible(
        find.text('Apply as unreviewed draft'),
        120,
        scrollable: find.byType(Scrollable).last,
      );
      await t.tap(find.text('Apply as unreviewed draft'));
      await t.pumpAndSettle();
      expect(n.findings, 'Old finding');
      expect(n.noteTitle, 'Existing');
      expect(n.notesEvidence, '');
      expect(n.transcript, source);
    },
  );
  testWidgets(
    'reviewed application stores unreviewed notes and quotes separately from transcript',
    (t) async {
      final n = Note(
        id: 'n',
        createdAt: DateTime(2026),
        type: 'Visit',
        audioPath: '',
        transcript: source,
      );
      var saves = 0;
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: StructuredNotesCard(
                note: n,
                onSaved: () async {
                  saves++;
                },
                onDraft: (text) async => NotesDraft.parse(fixture(), source),
              ),
            ),
          ),
        ),
      );
      await t.pumpAndSettle();
      await t.tap(find.text('Draft notes from transcript'));
      await t.pumpAndSettle();
      await t.tap(find.text('Send text and draft'));
      await t.pumpAndSettle();
      await t.scrollUntilVisible(
        find.text('Apply as unreviewed draft'),
        120,
        scrollable: find.byType(Scrollable).last,
      );
      await t.tap(find.text('Apply as unreviewed draft'));
      await t.pumpAndSettle();
      expect(saves, 2);
      expect(n.notesDraft, true);
      expect(n.notesOrigin, 'cloudflare-gemma4');
      expect(n.notesEvidence, contains('Source: No pesticide'));
      expect(n.transcript, source);
      final loaded = Note.fromJson(
        jsonDecode(jsonEncode(n.toJson())) as Map<String, dynamic>,
      );
      expect(loaded.notesEvidence, n.notesEvidence);
      expect(loaded.notesOrigin, n.notesOrigin);
    },
  );
  test(
    'large text rejected before network instead of silent partial summary',
    () async {
      await expectLater(
        requestNotesDraft(
          'https://invalid.test',
          'fixture',
          List.filled(100000, 'ప').join(),
        ),
        throwsStateError,
      );
    },
  );
  test('large multilingual transcript sections cover every code point without truncation or duplication', () {
    final text = List.filled(
      15000,
      'రైతు చెప్పాడు: పంట మచ్చలు. किसान ने कहा पंप बंद हुआ। No dose was recommended.\n',
    ).join();
    final sections = notesSourceSections(text);
    expect(sections.length, greaterThan(10));
    expect(sections.join(), text);
    expect(sections.every((s) => notesSectionInputBytes(s) <= 140000), true);
    for (final s in sections) {
      expect(utf8.decode(utf8.encode(s)), s);
    }
  });
  test('deterministic section combination retains every returned item, quote and suggested status', () {
    final a = NotesDraft.parse(fixture(), source),
        b = NotesDraft.parse(fixture(), source);
    final d = combineNotesSections([a, b]);
    expect(d.items('findings').length, 2);
    expect(d.section('findings'), contains('[Section 1/2]'));
    expect(d.section('findings'), contains('[Section 2/2]'));
    expect(d.evidence.split('Source: No pesticide').length, 3);
  });
  test('resume cache requires matching source hash, section count and valid quotes', () {
    String cache(String hash, int total, List<dynamic> drafts) =>
        jsonEncode({'hash': hash, 'total': total, 'drafts': drafts});
    expect(
      readNotesProgress(cache('hash', 2, [fixture()]), 'hash', [
        source,
        source,
      ]).length,
      1,
    );
    expect(
      readNotesProgress(cache('old', 2, [fixture()]), 'hash', [source, source]),
      isEmpty,
    );
    expect(
      readNotesProgress(cache('hash', 1, [fixture()]), 'hash', [
        source,
        source,
      ]),
      isEmpty,
    );
    expect(
      readNotesProgress(cache('hash', 1, [fixture(), fixture()]), 'hash', [
        source,
      ]),
      isEmpty,
    );
    expect(
      readNotesProgress(cache('hash', 1, [fixture()]), 'hash', [
        'Changed source without quotes',
      ]),
      isEmpty,
    );
    expect(readNotesProgress('broken', 'hash', [source]), isEmpty);
  });
}
