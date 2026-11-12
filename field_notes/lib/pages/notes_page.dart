import 'package:flutter/material.dart';
import 'package:intl/intl.dart';

import '../main.dart' show formatDuration;
import '../note.dart';

/// The Notes tab: every recorded note, newest first, searchable. Tapping a
/// note opens the review screen; import/export live here because they act
/// on notes.
class NotesPage extends StatefulWidget {
  const NotesPage({
    super.key,
    required this.notes,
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
    if (n.summary.isNotEmpty) return n.summary;
    if (n.transcript.isNotEmpty) {
      final words = n.transcript.trim().split(RegExp(r'\s+'));
      final head = words.take(7).join(' ');
      return words.length > 7 ? '$head...' : head;
    }
    return '${n.type} - ${DateFormat('h:mm a').format(n.createdAt)}';
  }

  Widget _buildNoteTile(BuildContext context, Note n) {
    final processing = widget.transcribingNoteId == n.id;
    final canTranscribe =
        widget.providerId != 'none' &&
        n.audioPath.toLowerCase().endsWith('.wav') &&
        n.transcript.isEmpty;
    return Card(
      margin: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
      child: ListTile(
        leading: Icon(
          processing
              ? Icons.hourglass_top
              : n.transcript.isEmpty
              ? Icons.mic
              : Icons.text_snippet_outlined,
          color: Theme.of(context).colorScheme.primary,
        ),
        title: Text(_titleFor(n), maxLines: 1, overflow: TextOverflow.ellipsis),
        subtitle: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '${n.recovered ? 'Recovered - ' : ''}${n.isEdited ? 'Edited - ' : ''}${n.reviewed ? 'Reviewed - ' : ''}${formatDuration(n.durationSec)}${n.transcript.isEmpty ? ' - audio only' : ''} - ${DateFormat('d MMM, h:mm a').format(n.createdAt)}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
            if (n.transcript.isNotEmpty)
              Text(
                n.transcript,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 12),
              ),
            if (processing)
              const Text(
                'Transcribing on this phone...',
                style: TextStyle(fontSize: 12),
              ),
            if (!processing && widget.cloudStates[n.id] == 'pending')
              const Text(
                'Sent for transcription - waiting for the result',
                style: TextStyle(fontSize: 12),
              ),
            if (!processing &&
                widget.cloudStates[n.id] != null &&
                widget.cloudStates[n.id] != 'pending')
              const Text(
                'Transcription did not finish - the app will retry',
                style: TextStyle(fontSize: 12, color: Colors.red),
              ),
          ],
        ),
        onTap: () => widget.onOpenReview(n),
        trailing: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (processing)
              const Padding(
                padding: EdgeInsets.only(right: 8),
                child: SizedBox(
                  width: 20,
                  height: 20,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
              )
            else if (canTranscribe)
              IconButton(
                icon: const Icon(Icons.text_fields),
                tooltip: 'Transcribe on this phone',
                onPressed: () => widget.onTranscribe(n),
              ),
            if (widget.onDelete != null)
              IconButton(
                icon: const Icon(Icons.delete_outline),
                tooltip: 'Delete note',
                onPressed: () => widget.onDelete!(n),
              ),
            IconButton(
              icon: const Icon(Icons.ios_share),
              tooltip: 'Export or share note',
              onPressed: () => widget.onShare(n),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final visible = _visible;
    return Scaffold(
      appBar: AppBar(
        title: const Text('Notes'),
        actions: [
          if (widget.onTrash != null)
            IconButton(
              icon: const Icon(Icons.delete_outline),
              tooltip: 'Recently deleted',
              onPressed: widget.onTrash,
            ),
          IconButton(
            icon: const Icon(Icons.file_upload_outlined),
            tooltip: 'Import notes',
            onPressed: widget.onImport,
          ),
          IconButton(
            icon: const Icon(Icons.file_download_outlined),
            tooltip: 'Export notes',
            onPressed: widget.onExport,
          ),
        ],
      ),
      body: Column(
        children: [
          if (widget.notes.isNotEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
              child: TextField(
                decoration: const InputDecoration(
                  prefixIcon: Icon(Icons.search),
                  hintText: 'Search notes',
                  border: OutlineInputBorder(),
                  isDense: true,
                ),
                onChanged: (v) => setState(() => _query = v),
              ),
            ),
          Expanded(
            child: widget.notes.isEmpty
                ? const Center(
                    child: Text(
                      'No notes yet. Record your first field visit.',
                      style: TextStyle(fontSize: 16),
                    ),
                  )
                : visible.isEmpty
                ? const Center(
                    child: Text(
                      'No notes match your search.',
                      style: TextStyle(fontSize: 16),
                    ),
                  )
                : ListView.builder(
                    padding: const EdgeInsets.symmetric(vertical: 8),
                    itemCount: visible.length,
                    itemBuilder: (c, i) => _buildNoteTile(c, visible[i]),
                  ),
          ),
        ],
      ),
    );
  }
}
