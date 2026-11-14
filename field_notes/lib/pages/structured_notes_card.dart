import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';

import '../note.dart';
import '../notes_draft.dart';
import '../fn_theme.dart';

/// Deterministic source excerpts, never inferred facts, tasks, people or dates.
String draftNoteExcerpts(String transcript) {
  final bounded = transcript.length > 3000
      ? '${transcript.substring(0, 3000)} [excerpt ends]'
      : transcript;
  final parts = bounded
      .trim()
      .split(RegExp(r'(?<=[.!?।])\s+|\n+'))
      .where((x) => x.trim().isNotEmpty)
      .take(4);
  return parts.map((s) => '• ${s.trim()}').join('\n');
}

class StructuredNotesCard extends StatefulWidget {
  const StructuredNotesCard({
    super.key,
    required this.note,
    required this.onSaved,
    this.onDraft,
  });
  final Note note;
  final Future<NotesDraft> Function(String text)? onDraft;
  final Future<void> Function() onSaved;
  @override
  State<StructuredNotesCard> createState() => _StructuredNotesCardState();
}

class _StructuredNotesCardState extends State<StructuredNotesCard> {
  bool drafting = false;
  String draftProgress = '';
  Future<void> generate() async {
    final n = widget.note;
    final source = n.transcript;
    final sections = notesSourceSections(source);
    final hash = sha256.convert(utf8.encode(source)).toString();
    final yes = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('Draft notes from this transcript?'),
        content: const SingleChildScrollView(
          child: Text(
            'Sends saved transcript text, not audio, through your private service to Cloudflare-hosted Gemma. Nothing is sent automatically.\n\nAI may miss negatives, confuse speakers or make wrong claims. Review the quotes before applying. Suggestions are not commitments. Existing notes stay unchanged until you apply.\n\nUses the shared free allowance. Full text is sent in lossless sections; long notes may take several days. Drafts stay on this phone to resume. Your private server caches source-quoted results for up to 24 hours.',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(c, true),
            child: const Text('Send text and draft'),
          ),
        ],
      ),
    );
    if (yes != true || !mounted) return;
    setState(() => drafting = true);
    try {
      var cache = <String, dynamic>{
        'hash': hash,
        'total': sections.length,
        'drafts': <dynamic>[],
      };
      cache['drafts'] = readNotesProgress(n.notesProgress, hash, sections);
      final completed = (cache['drafts'] as List).cast<dynamic>();
      for (var i = completed.length; i < sections.length; i++) {
        final part = await widget.onDraft!(sections[i]);
        completed.add(part.data);
        cache['drafts'] = completed;
        final previousProgress = n.notesProgress;
        n.notesProgress = jsonEncode(cache);
        try {
          await widget.onSaved();
        } catch (_) {
          n.notesProgress = previousProgress;
          throw StateError(
            'Could not save draft progress. Existing notes are unchanged. Check phone storage before resuming.',
          );
        }
        if (mounted)
          setState(
            () => draftProgress =
                '${completed.length}/${sections.length} transcript sections drafted',
          );
      }
      final parts = <NotesDraft>[
        for (var i = 0; i < sections.length; i++)
          NotesDraft.parse(
            Map<String, dynamic>.from(completed[i] as Map),
            sections[i],
          ),
      ];
      final d = combineNotesSections(parts);
      if (!mounted) return;
      setState(() => drafting = false);
      final apply = await showModalBottomSheet<bool>(
        context: context,
        isScrollControlled: true,
        useSafeArea: true,
        builder: (c) => DraggableScrollableSheet(
          expand: false,
          initialChildSize: 0.85,
          minChildSize: 0.5,
          maxChildSize: 0.95,
          builder: (c, scroll) => ListView(
            controller: scroll,
            padding: const EdgeInsets.all(20),
            children: [
              const Text('Review AI draft', style: FnText.heading),
              const SizedBox(height: 8),
              const Text(
                'Not complete or verified. Compare all source quotes with the recording, especially reported claims, negation and proposed tasks. Applying replaces the separate Notes fields only. No Calendar event is created.',
              ),
              Text(d.title, style: FnText.title),
              for (final g in [
                'findings',
                'observations',
                'follow_ups',
                'uncertainties',
              ]) ...[
                const SizedBox(height: 16),
                Text(
                  {
                    'findings': 'Key findings',
                    'observations': 'Observations',
                    'follow_ups': 'Suggested follow-ups',
                    'uncertainties': 'Uncertainties',
                  }[g]!,
                  style: FnText.title,
                ),
                for (final item in d.items(g))
                  Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '${item['text']}${g == 'follow_ups' ? ' (suggested, not agreed)' : ''}',
                          style: FnText.body,
                        ),
                        Text(
                          'Source: ${(item['quotes'] as List).join(' | ')}',
                          style: FnText.caption,
                        ),
                      ],
                    ),
                  ),
              ],
              const SizedBox(height: 20),
              OutlinedButton(
                onPressed: () => Navigator.pop(c, false),
                child: const Text('Keep existing notes'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(c, true),
                child: const Text('Apply as unreviewed draft'),
              ),
            ],
          ),
        ),
      );
      if (apply != true) return;
      if (n.transcript != source)
        throw StateError(
          'The transcript changed. Existing notes are unchanged; start a fresh draft.',
        );
      final old = (
        n.noteTitle,
        n.findings,
        n.observations,
        n.followUps,
        n.notesDraft,
        n.notesOrigin,
        n.notesEvidence,
      );
      n.noteTitle = d.title;
      n.findings = d.section('findings');
      n.observations = [
        d.section('observations'),
        if (d.items('uncertainties').isNotEmpty)
          'Uncertainties\n${d.section('uncertainties')}',
      ].where((s) => s.isNotEmpty).join('\n\n');
      n.followUps = d.section('follow_ups');
      n.notesDraft = true;
      n.notesOrigin = 'cloudflare-gemma4';
      n.notesEvidence = d.evidence;
      try {
        await widget.onSaved();
      } catch (_) {
        n.noteTitle = old.$1;
        n.findings = old.$2;
        n.observations = old.$3;
        n.followUps = old.$4;
        n.notesDraft = old.$5;
        n.notesOrigin = old.$6;
        n.notesEvidence = old.$7;
        rethrow;
      }
    } catch (e) {
      if (mounted)
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              e is StateError ? e.message.toString() : 'Could not finish all notes sections. Completed section drafts remain on this phone. Existing notes and transcript are unchanged. Tap again to resume; no automatic retry.',
            ),
          ),
        );
    } finally {
      if (mounted) setState(() => drafting = false);
    }
  }

  Future<void> edit() async {
    final n = widget.note;
    final title = TextEditingController(text: n.noteTitle),
        findings = TextEditingController(text: n.findings),
        observations = TextEditingController(text: n.observations),
        followUps = TextEditingController(text: n.followUps);
    var draft = n.notesDraft;
    var origin = n.notesOrigin;
    final save = await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      backgroundColor: FnColors.background,
      builder: (c) => StatefulBuilder(
        builder: (c, setLocal) => Padding(
          padding: EdgeInsets.fromLTRB(
            20,
            16,
            20,
            MediaQuery.viewInsetsOf(c).bottom + 20,
          ),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text('Write proper notes', style: FnText.heading),
                const SizedBox(height: 8),
                const Text(
                  'Separate from the transcript. Add what matters and check names, quantities and dates against the audio.',
                  style: FnText.body,
                ),
                for (final e in [
                  (title, 'Note title'),
                  (findings, 'Key findings'),
                  (observations, 'Observations'),
                  (followUps, 'Follow-ups'),
                ])
                  Padding(
                    padding: const EdgeInsets.only(top: 14),
                    child: TextField(
                      controller: e.$1,
                      maxLines: e.$1 == title ? 1 : null,
                      minLines: e.$1 == title ? 1 : 2,
                      decoration: InputDecoration(
                        labelText: e.$2,
                        filled: true,
                        fillColor: Colors.white,
                        border: const OutlineInputBorder(),
                      ),
                    ),
                  ),
                if (n.transcript.trim().isNotEmpty)
                  TextButton.icon(
                    icon: const Icon(Icons.format_quote),
                    label: const Text('Start with transcript excerpts'),
                    onPressed: () async {
                      final yes = await showDialog<bool>(
                        context: c,
                        builder: (d) => AlertDialog(
                          title: const Text('Copy source excerpts?'),
                          content: const Text(
                            'Copies up to four sentences into Key findings for you to rewrite. This is not an AI summary. It may miss important points or include transcription errors. It does not infer observations or follow-ups. Existing findings in this editor will be replaced.',
                          ),
                          actions: [
                            TextButton(
                              onPressed: () => Navigator.pop(d, false),
                              child: const Text('Cancel'),
                            ),
                            FilledButton(
                              onPressed: () => Navigator.pop(d, true),
                              child: const Text('Copy excerpts'),
                            ),
                          ],
                        ),
                      );
                      if (yes == true) {
                        findings.text = draftNoteExcerpts(n.transcript);
                        setLocal(() {
                          draft = true;
                          origin = 'source-excerpts';
                        });
                      }
                    },
                  ),
                if (draft)
                  CheckboxListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text(
                      'I checked these notes against the recording',
                    ),
                    value: !draft,
                    onChanged: (v) => setLocal(() => draft = v != true),
                  ),
                const SizedBox(height: 12),
                Wrap(
                  spacing: 12,
                  children: [
                    TextButton(
                      onPressed: () => Navigator.pop(c, false),
                      child: const Text('Cancel'),
                    ),
                    FilledButton(
                      onPressed: () => Navigator.pop(c, true),
                      child: const Text('Save notes'),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
    if (save == true) {
      final old = (
        n.noteTitle,
        n.findings,
        n.observations,
        n.followUps,
        n.notesDraft,
        n.notesOrigin,
      );
      n.noteTitle = title.text.trim();
      n.findings = findings.text.trim();
      n.observations = observations.text.trim();
      n.followUps = followUps.text.trim();
      n.notesDraft = draft;
      n.notesOrigin = origin;
      try {
        await widget.onSaved();
        if (mounted) setState(() {});
      } catch (_) {
        n.noteTitle = old.$1;
        n.findings = old.$2;
        n.observations = old.$3;
        n.followUps = old.$4;
        n.notesDraft = old.$5;
        n.notesOrigin = old.$6;
        if (mounted)
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text(
                'Could not save notes. Original notes and transcript are unchanged.',
              ),
            ),
          );
      }
    }
    // The route's exit animation can still reference the fields for a frame.
    await Future<void>.delayed(const Duration(milliseconds: 350));
    title.dispose();
    findings.dispose();
    observations.dispose();
    followUps.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final n = widget.note;
    final empty = [
      n.noteTitle,
      n.findings,
      n.observations,
      n.followUps,
    ].every((s) => s.isEmpty);
    return Card(
      color: FnColors.card,
      shape: FnShape.card,
      elevation: 0,
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Expanded(child: Text('Notes', style: FnText.title)),
                TextButton.icon(
                  onPressed: edit,
                  icon: const Icon(Icons.edit_outlined, size: 18),
                  label: Text(empty ? 'Create notes' : 'Edit notes'),
                ),
              ],
            ),
            if (n.transcript.trim().isNotEmpty)
              TextButton.icon(
                onPressed: drafting || widget.onDraft == null ? null : generate,
                icon: drafting
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.auto_awesome_outlined),
                label: Text(
                  drafting
                      ? (draftProgress.isEmpty
                            ? 'Drafting from saved text...'
                            : draftProgress)
                      : widget.onDraft == null
                      ? 'Link private cloud service for AI notes'
                      : 'Draft notes from transcript',
                ),
              ),
            if (n.notesEvidence.isNotEmpty)
              ExpansionTile(
                title: const Text('Draft source quotes'),
                children: [
                  Padding(
                    padding: const EdgeInsets.all(12),
                    child: SelectableText(n.notesEvidence),
                  ),
                ],
              ),
            if (empty)
              const Text(
                'Key findings, observations and follow-ups belong here. Your full transcript stays separate below.',
                style: FnText.body,
              ),
            if (n.notesDraft)
              Text(
                n.notesOrigin == 'cloudflare-gemma4'
                    ? 'Unreviewed AI draft - check sources and missing details'
                    : 'Unreviewed source excerpts - not an AI summary',
                style: FnText.caption,
              ),
            for (final e in [
              (n.findings, 'Key findings'),
              (n.observations, 'Observations'),
              (n.followUps, 'Follow-ups'),
            ])
              if (e.$1.isNotEmpty) ...[
                const SizedBox(height: 10),
                Text(e.$2, style: FnText.title),
                const SizedBox(height: 4),
                Text(e.$1, style: FnText.body),
              ],
          ],
        ),
      ),
    );
  }
}
