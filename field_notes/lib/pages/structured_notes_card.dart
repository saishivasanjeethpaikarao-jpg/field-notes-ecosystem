import 'package:flutter/material.dart';

import '../note.dart';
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
  });
  final Note note;
  final Future<void> Function() onSaved;
  @override
  State<StructuredNotesCard> createState() => _StructuredNotesCardState();
}

class _StructuredNotesCardState extends State<StructuredNotesCard> {
  Future<void> edit() async {
    final n = widget.note;
    final title = TextEditingController(text: n.noteTitle),
        findings = TextEditingController(text: n.findings),
        observations = TextEditingController(text: n.observations),
        followUps = TextEditingController(text: n.followUps);
    var draft = n.notesDraft;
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
                        setLocal(() => draft = true);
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
      );
      n.noteTitle = title.text.trim();
      n.findings = findings.text.trim();
      n.observations = observations.text.trim();
      n.followUps = followUps.text.trim();
      n.notesDraft = draft;
      try {
        await widget.onSaved();
        if (mounted) setState(() {});
      } catch (_) {
        n.noteTitle = old.$1;
        n.findings = old.$2;
        n.observations = old.$3;
        n.followUps = old.$4;
        n.notesDraft = old.$5;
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
            if (empty)
              const Text(
                'Key findings, observations and follow-ups belong here. Your full transcript stays separate below.',
                style: FnText.body,
              ),
            if (n.notesDraft)
              const Text(
                'Unreviewed source excerpts - not an AI summary',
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
