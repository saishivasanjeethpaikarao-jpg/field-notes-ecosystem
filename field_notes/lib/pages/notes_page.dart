import 'package:clock/clock.dart';
import 'package:flutter/material.dart';
import 'package:intl/intl.dart';

import '../fn_theme.dart';
import '../main.dart' show formatDuration;
import '../note.dart';

/// The Notes tab: every recorded note, newest first, searchable. Tapping a
/// note opens the review screen; import/export live here because they act
/// on notes.
class NotesPage extends StatefulWidget {
  const NotesPage({
    super.key,
    required this.notes,
    this.profileName = '',
    required this.providerId,
    required this.transcribingNoteId,
    this.cloudStates = const {},
    required this.onOpenReview,
    required this.onShare,
    required this.onTranscribe,
    required this.onImport,
    required this.onExport,
    this.onDelete,
    this.onTrash,
  });

  final List<Note> notes;

  /// The name from the local profile (Settings > Your profile). Empty when
  /// not set - the greeting stays impersonal then.
  final String profileName;
  final String providerId;
  final String? transcribingNoteId;

  /// Cloud transcription state per note id: 'pending' or an error message.
  /// Shown honestly on the tile - a waiting note is never shown as done.
  final Map<String, String> cloudStates;
  final void Function(Note) onOpenReview;
  final void Function(Note) onShare;
  final void Function(Note) onTranscribe;
  final VoidCallback onImport;
  final VoidCallback onExport;
  final void Function(Note)? onDelete;
  final VoidCallback? onTrash;

  @override
  State<NotesPage> createState() => _NotesPageState();
}

class _NotesPageState extends State<NotesPage> {
  String _query = '';

  List<Note> get _visible {
    if (_query.trim().isEmpty) return widget.notes;
    final q = _query.trim().toLowerCase();
    return widget.notes
        .where(
          (n) =>
              n.transcript.toLowerCase().contains(q) ||
              [
                n.noteTitle,
                n.findings,
                n.observations,
                n.followUps,
                n.placeLabel,
                n.location?.resolvedPlace ?? '',
              ].any((v) => v.toLowerCase().contains(q)) ||
              n.details.toLowerCase().contains(q) ||
              n.type.toLowerCase().contains(q) ||
              DateFormat('d MMM yyyy')
                  .format(n.createdAt)
                  .toLowerCase()
                  .contains(q),
        )
        .toList();
  }

  /// A title the user recognizes the note by: the first words of the
  /// transcript when there is one, the note type and time otherwise.
  String _titleFor(Note n) {
    if (n.noteTitle.isNotEmpty) return n.noteTitle;
    if (n.placeLabel.isNotEmpty) return n.placeLabel;
    if (n.location?.resolvedPlace.isNotEmpty == true) {
      return n.location!.resolvedPlace;
    }
    if (n.transcript.isNotEmpty) {
      final firstLine = n.transcript.trim().split('\n').first.trim();
      if (firstLine.length <= 42) return firstLine;
      return '${firstLine.substring(0, 42).trimRight()}…';
    }
    return '${n.type} - ${DateFormat('h:mm a').format(n.createdAt)}';
  }

  /// The type-and-time line under the title. Omitted when it would only
  /// repeat the title (a note with no transcript, title or place yet).
  String? _subtitleFor(Note n, String title) {
    final s = '${n.type} - ${DateFormat('h:mm a').format(n.createdAt)}';
    return s == title ? null : s;
  }

  /// The honest state of a note, driving the status chip. A waiting note
  /// is never shown as done.
  ({String label, Color bg, Color fg}) _statusFor(Note n) {
    final cloud = widget.cloudStates[n.id];
    if (widget.transcribingNoteId == n.id || cloud == 'pending') {
      return (
        label: 'Transcribing',
        bg: FnColors.workingBg,
        fg: FnColors.workingInk,
      );
    }
    if (cloud != null && cloud != 'pending') {
      return (
        label: n.speechJobProvider == 'gemini'
            ? 'Speech paused'
            : 'Retry pending',
        bg: FnColors.workingBg,
        fg: Colors.red,
      );
    }
    if (n.transcript.isNotEmpty || n.summary.isNotEmpty) {
      return (label: 'Ready', bg: FnColors.readyBg, fg: FnColors.primary);
    }
    return (label: 'Recorded', bg: FnColors.chipBg, fg: FnColors.sandInk);
  }

  Widget _buildNoteCard(BuildContext context, Note n) {
    final status = _statusFor(n);
    final canTranscribe =
        widget.providerId != 'none' &&
        n.audioPath.toLowerCase().endsWith('.wav') &&
        n.transcript.isEmpty;
    final flags = <String>[
      if (n.recovered) 'Recovered',
      if (n.isEdited) 'Edited',
      if (n.reviewed) 'Reviewed',
    ];
    final snippet = n.findings.isNotEmpty
        ? n.findings
        : n.observations.isNotEmpty
        ? n.observations
        : n.followUps.isNotEmpty
        ? n.followUps
        : n.speechProgress.isNotEmpty
        ? n.speechProgress
        : n.transcript.isNotEmpty
        ? n.transcript
        : (n.details.isNotEmpty
              ? n.details
              : 'Audio only - not transcribed yet.');
    return Container(
      key: Key('note-card-${n.id}'),
      margin: const EdgeInsets.symmetric(horizontal: 18, vertical: 7),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: FnColors.card,
        borderRadius: BorderRadius.circular(FnShape.cardRadius),
        boxShadow: fnCardShadow(),
      ),
      child: InkWell(
        borderRadius: BorderRadius.circular(FnShape.cardRadius),
        onTap: () => widget.onOpenReview(n),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Container(
                  width: 52,
                  height: 52,
                  decoration: BoxDecoration(
                    color: FnColors.badgeBg,
                    borderRadius: BorderRadius.circular(14),
                  ),
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Text(
                        DateFormat('d').format(n.createdAt),
                        style: const TextStyle(
                          fontSize: 20,
                          fontWeight: FontWeight.w700,
                          color: FnColors.primary,
                          height: 1,
                        ),
                      ),
                      Text(
                        DateFormat('MMM').format(n.createdAt).toUpperCase(),
                        style: const TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w600,
                          color: Color(0xFF4C6B50),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Builder(
                    builder: (context) {
                      final title = _titleFor(n);
                      final subtitle = _subtitleFor(n, title);
                      return Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: FnText.title,
                          ),
                          if (subtitle != null) ...[
                            const SizedBox(height: 2),
                            Text(
                              subtitle,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: FnText.caption,
                            ),
                          ],
                        ],
                      );
                    },
                  ),
                ),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 4,
                  ),
                  decoration: BoxDecoration(
                    color: status.bg,
                    borderRadius: BorderRadius.circular(999),
                  ),
                  child: Text(
                    status.label,
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w700,
                      color: status.fg,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            Text(
              snippet,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: FnText.body,
            ),
            const SizedBox(height: 10),
            Row(
              children: [
                // A recovered note can have no reliable length
                // metadata - say so instead of a fake 00:00.
                _pill(
                  n.durationSec > 0 ? formatDuration(n.durationSec) : 'unknown',
                ),
                for (final f in flags) ...[const SizedBox(width: 6), _pill(f)],
                const Spacer(),
                if (canTranscribe)
                  IconButton(
                    visualDensity: VisualDensity.compact,
                    icon: const Icon(Icons.text_fields, size: 20),
                    tooltip: 'Transcribe on this phone',
                    color: FnColors.primary,
                    onPressed: () => widget.onTranscribe(n),
                  ),
                PopupMenuButton<String>(
                  icon: const Icon(
                    Icons.more_vert,
                    size: 20,
                    color: FnColors.muted,
                  ),
                  tooltip: 'Note actions',
                  onSelected: (v) {
                    if (v == 'share') widget.onShare(n);
                    if (v == 'delete') widget.onDelete?.call(n);
                  },
                  itemBuilder: (c) => [
                    const PopupMenuItem(
                      value: 'share',
                      child: Text('Export or share'),
                    ),
                    if (widget.onDelete != null)
                      const PopupMenuItem(
                        value: 'delete',
                        child: Text('Delete note'),
                      ),
                  ],
                ),
                InkWell(
                  borderRadius: BorderRadius.circular(999),
                  onTap: () => widget.onOpenReview(n),
                  child: Container(
                    width: 40,
                    height: 40,
                    decoration: const BoxDecoration(
                      color: FnColors.primary,
                      shape: BoxShape.circle,
                    ),
                    child: const Icon(
                      Icons.play_arrow,
                      color: Colors.white,
                      size: 22,
                    ),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _pill(String text) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      decoration: BoxDecoration(
        color: FnColors.chipBg,
        borderRadius: BorderRadius.circular(999),
      ),
      child: Text(text, style: FnText.chip),
    );
  }

  /// Group label for a note's day: Today / Yesterday / the full date.
  String _dayLabel(DateTime day) {
    final now = clock.now();
    final today = DateTime(now.year, now.month, now.day);
    final d = DateTime(day.year, day.month, day.day);
    if (d == today) return 'Today';
    if (d == today.subtract(const Duration(days: 1))) return 'Yesterday';
    return DateFormat('EEEE, d MMMM yyyy').format(d);
  }

  /// List entries for the scroll view: day headers interleaved with notes,
  /// newest first. Search results stay a flat list.
  List<Object> get _entries {
    final visible = _visible;
    if (_query.trim().isNotEmpty) return List<Object>.from(visible);
    final entries = <Object>[];
    String? lastLabel;
    for (final n in visible) {
      final label = _dayLabel(n.createdAt);
      if (label != lastLabel) {
        entries.add(label);
        lastLabel = label;
      }
      entries.add(n);
    }
    return entries;
  }

  String _greeting() {
    final h = clock.now().hour;
    final base = h < 12
        ? 'Good morning'
        : h < 17
        ? 'Good afternoon'
        : 'Good evening';
    final name = widget.profileName.trim();
    return name.isEmpty ? base : '$base, $name';
  }

  @override
  Widget build(BuildContext context) {
    final visible = _visible;
    return Scaffold(
      backgroundColor: FnColors.background,
      body: SafeArea(
        child: CustomScrollView(
          slivers: [
            SliverToBoxAdapter(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(20, 14, 12, 0),
                child: Row(
                  children: [
                    const FnBrandMark(size: 44),
                    const SizedBox(width: 12),
                    const Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text('Field Notes', style: FnText.heading),
                          Text(
                            'On this phone · not synced',
                            style: FnText.caption,
                          ),
                        ],
                      ),
                    ),
                    if (widget.onTrash != null)
                      IconButton(
                        icon: const Icon(
                          Icons.delete_outline,
                          color: FnColors.muted,
                        ),
                        tooltip: 'Recently deleted',
                        onPressed: widget.onTrash,
                      ),
                    PopupMenuButton<String>(
                      icon: const Icon(Icons.more_vert, color: FnColors.muted),
                      tooltip: 'Notes options',
                      onSelected: (v) {
                        if (v == 'import') widget.onImport();
                        if (v == 'export') widget.onExport();
                      },
                      itemBuilder: (c) => const [
                        PopupMenuItem(
                          value: 'import',
                          child: Text('Import notes'),
                        ),
                        PopupMenuItem(
                          value: 'export',
                          child: Text('Export notes'),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
            SliverToBoxAdapter(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(20, 14, 20, 0),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      DateFormat('EEEE, d MMMM')
                          .format(clock.now())
                          .toUpperCase(),
                      style: const TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: Color(0xFF8A846E),
                        letterSpacing: 1.2,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(_greeting(), style: FnText.heading),
                  ],
                ),
              ),
            ),
            if (widget.notes.isNotEmpty)
              SliverToBoxAdapter(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(18, 14, 18, 4),
                  child: Container(
                    decoration: BoxDecoration(
                      color: FnColors.card,
                      borderRadius: BorderRadius.circular(14),
                      boxShadow: fnCardShadow(),
                    ),
                    child: TextField(
                      decoration: const InputDecoration(
                        prefixIcon: Icon(Icons.search, color: FnColors.faint),
                        hintText: 'Search notes, people, villages...',
                        hintStyle: TextStyle(color: FnColors.faint),
                        border: InputBorder.none,
                        contentPadding: EdgeInsets.symmetric(vertical: 14),
                      ),
                      onChanged: (v) => setState(() => _query = v),
                    ),
                  ),
                ),
              ),
            if (widget.notes.isNotEmpty && _query.trim().isNotEmpty)
              SliverToBoxAdapter(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(20, 14, 20, 4),
                  child: Text(
                    '${visible.length} match${visible.length == 1 ? '' : 'es'}',
                    style: const TextStyle(
                      fontSize: 17,
                      fontWeight: FontWeight.w700,
                      color: FnColors.deepGreen,
                    ),
                  ),
                ),
              ),
            if (widget.notes.isEmpty)
              SliverFillRemaining(
                hasScrollBody: false,
                child: Center(
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Container(
                        width: 72,
                        height: 72,
                        decoration: const BoxDecoration(
                          color: FnColors.badgeBg,
                          shape: BoxShape.circle,
                        ),
                        child: const Icon(
                          Icons.mic_none_rounded,
                          size: 34,
                          color: FnColors.primary,
                        ),
                      ),
                      const SizedBox(height: 14),
                      const Text('No notes yet', style: FnText.title),
                      const SizedBox(height: 4),
                      const Text(
                        'No notes yet. Record your first field visit.',
                        textAlign: TextAlign.center,
                        style: TextStyle(fontSize: 16, color: FnColors.muted),
                      ),
                    ],
                  ),
                ),
              )
            else if (visible.isEmpty)
              const SliverFillRemaining(
                hasScrollBody: false,
                child: Center(
                  child: Text(
                    'No notes match your search.',
                    style: TextStyle(fontSize: 16, color: FnColors.muted),
                  ),
                ),
              )
            else
              SliverList.builder(
                itemCount: _entries.length,
                itemBuilder: (c, i) {
                  final entry = _entries[i];
                  if (entry is String) {
                    return Padding(
                      padding: EdgeInsets.fromLTRB(20, i == 0 ? 12 : 18, 20, 3),
                      child: Text(
                        entry.toUpperCase(),
                        style: const TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                          color: Color(0xFF8A846E),
                          letterSpacing: 1.2,
                        ),
                      ),
                    );
                  }
                  return _buildNoteCard(c, entry as Note);
                },
              ),
            const SliverToBoxAdapter(child: SizedBox(height: 24)),
          ],
        ),
      ),
    );
  }
}
