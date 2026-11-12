import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:url_launcher/url_launcher.dart';

import 'audio_player_card.dart';
import 'date_suggestions.dart';
import 'note.dart';
import 'transcription.dart';

/// The screen that opens right after a recording stops, and again whenever a
/// note is opened for review. This is where the user checks what the app
/// heard: transcribe (when a model is ready), fix mistakes, add missing
/// details, and approve any date into Google Calendar. The raw transcript is
/// always kept - corrections live alongside it, never over it.
class ReviewScreen extends StatefulWidget {
  final Note note;

  /// Whether "Transcribe now" can run (provider chosen, WAV audio).
  final bool canTranscribe;

  /// Why transcription is unavailable, shown when [canTranscribe] is false.
  final String transcribeUnavailableReason;

  /// Runs the actual transcription. Injectable so tests never touch the
  /// speech engine.
  final Future<TranscriptResult> Function()? onTranscribe;

  /// Called after every save so the parent persists the note list.
  final Future<void> Function() onSaved;

  /// Shares the note's recording and text through the system share sheet.
  final VoidCallback? onShareAudio;

  /// Saves a copy of the recording to a destination the user picks.
  final VoidCallback? onSaveCopyAudio;

  /// Tests set this so no platform audio channel is touched.
  final bool debugDisablePlayback;
  final VoidCallback? onExport;
  final Future<bool> Function()? onDelete;

  const ReviewScreen({
    super.key,
    required this.note,
    required this.canTranscribe,
    this.transcribeUnavailableReason = '',
    this.onTranscribe,
    required this.onSaved,
    this.onShareAudio,
    this.onSaveCopyAudio,
    this.debugDisablePlayback = false,
    this.onExport,
    this.onDelete,
  });

  @override
  State<ReviewScreen> createState() => _ReviewScreenState();
}

class _ReviewScreenState extends State<ReviewScreen> {
  late final TextEditingController _transcriptCtrl;
  late final TextEditingController _detailsCtrl;
  bool _busy = false;
  bool _allowClose = false;
  late String _loadedTranscript;
  late String _loadedDetails;
  bool _showOriginal = false;

  @override
  void initState() {
    super.initState();
    _loadedTranscript = widget.note.transcript;
    _loadedDetails = widget.note.details;
    _transcriptCtrl = TextEditingController(text: widget.note.transcript);
    _detailsCtrl = TextEditingController(text: widget.note.details);
  }

  @override
  void dispose() {
    _transcriptCtrl.dispose();
    _detailsCtrl.dispose();
    super.dispose();
  }

  void _snack(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
  }

  Future<void> _transcribe() async {
    if (widget.onTranscribe == null) return;
    setState(() => _busy = true);
    final result = await widget.onTranscribe!();
    if (!mounted) return;
    setState(() => _busy = false);
    if (result.status == TranscriptionStatus.done) {
      setState(() {
        widget.note.speakersSeparated =
            result.speakersSeparated ?? widget.note.speakersSeparated;
        widget.note.transcriptionEngine = result.engine;
        widget.note.originalTranscript = result.text;
        widget.note.transcript = result.text;
        _transcriptCtrl.text = result.text;
        _loadedTranscript = result.text;
      });
      await widget.onSaved();
      _snack('Transcript added. Check it and fix anything wrong below.');
    } else if (result.status == TranscriptionStatus.pending) {
      _snack('Sent for transcription. Return to Notes to check the result.');
    } else {
      _snack(result.error ?? 'Transcription did not work on this recording.');
    }
  }

  Future<void> _addToCalendar(DateSuggestion s) async {
    final title =
        'Field visit - ${DateFormat('d MMM').format(widget.note.createdAt)}';
    final url = calendarTemplateUrl(s, title);
    try {
      final ok = await launchUrl(url, mode: LaunchMode.externalApplication);
      if (!ok) _snack('Could not open Google Calendar on this phone.');
    } catch (_) {
      _snack('Could not open Google Calendar on this phone.');
    }
  }

  bool get _dirty =>
      _transcriptCtrl.text.trim() != _loadedTranscript ||
      _detailsCtrl.text.trim() != _loadedDetails;

  Future<bool> _persistEdits() async {
    final previousTranscript = widget.note.transcript;
    final previousDetails = widget.note.details;
    final previousReviewed = widget.note.reviewed;
    if (_transcriptCtrl.text.trim() != _loadedTranscript)
      widget.note.transcript = _transcriptCtrl.text.trim();
    if (_detailsCtrl.text.trim() != _loadedDetails)
      widget.note.details = _detailsCtrl.text.trim();
    widget.note.reviewed = true;
    try {
      await widget.onSaved();
      if (mounted)
        setState(() {
          _loadedTranscript = _transcriptCtrl.text.trim();
          _loadedDetails = _detailsCtrl.text.trim();
        });
      return true;
    } catch (_) {
      widget.note.transcript = previousTranscript;
      widget.note.details = previousDetails;
      widget.note.reviewed = previousReviewed;
      _snack('Could not save. Your edits are still here; try again.');
      return false;
    }
  }

  Future<void> _saveAndClose() async {
    if (!await _persistEdits() || !mounted) return;
    setState(() => _allowClose = true);
    await WidgetsBinding.instance.endOfFrame;
    if (mounted) Navigator.of(context).pop();
  }

  Future<void> _exportSaved(VoidCallback? action) async {
    if (action == null) return;
    if (_dirty) {
      final save = await showDialog<bool>(
        context: context,
        builder: (dialog) => AlertDialog(
          title: const Text('Save edits before sharing?'),
          content: const Text(
            'This export includes the note\'s saved transcript and details. Save your current changes first?',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialog, false),
              child: const Text('Keep editing'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(dialog, true),
              child: const Text('Save and continue'),
            ),
          ],
        ),
      );
      if (save != true || !await _persistEdits() || !mounted) return;
    }
    action();
  }

  Future<void> _delete() async {
    if (widget.onDelete == null || !await widget.onDelete!() || !mounted)
      return;
    setState(() => _allowClose = true);
    await WidgetsBinding.instance.endOfFrame;
    if (mounted) Navigator.of(context).pop();
  }

  Future<void> _confirmDiscard() async {
    final discard = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('Discard changes?'),
        content: const Text(
          'Your edits are not saved yet. Save them, or leave without saving?',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(c).pop(false),
            child: const Text('Keep editing'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(c).pop(true),
            child: const Text('Discard'),
          ),
        ],
      ),
    );
    if (discard == true && mounted) {
      setState(() => _allowClose = true);
      await WidgetsBinding.instance.endOfFrame;
      if (mounted) Navigator.of(context).pop();
    }
  }

  @override
  Widget build(BuildContext context) {
    final n = widget.note;
    final suggestions = findDateSuggestions(
      '${_transcriptCtrl.text}\n${_detailsCtrl.text}',
      n.createdAt,
    );
    return PopScope(
      canPop: _allowClose || !_dirty,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _confirmDiscard();
      },
      child: Scaffold(
        appBar: AppBar(
          title: const Text('Review note'),
          actions: [
            TextButton(onPressed: _saveAndClose, child: const Text('Save')),
          ],
        ),
        body: ListView(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
          children: [
            Text(
              '${n.type} - ${DateFormat('d MMM yyyy, h:mm a').format(n.createdAt)} - ${n.durationSec ~/ 60} min ${n.durationSec % 60} sec',
              style: Theme.of(context).textTheme.titleMedium,
            ),
            const SizedBox(height: 16),
            Card(
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Recording',
                      style: Theme.of(context).textTheme.titleSmall,
                    ),
                    const SizedBox(height: 8),
                    RecordingPlayerCard(
                      audioPath: n.audioPath,
                      expectedDuration: Duration(seconds: n.durationSec),
                      onShare: widget.onShareAudio == null
                          ? null
                          : () => _exportSaved(widget.onShareAudio),
                      onSaveCopy: widget.onSaveCopyAudio,
                      debugDisablePlayback: widget.debugDisablePlayback,
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 12),
            if (widget.onExport != null || widget.onDelete != null) ...[
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  if (widget.onExport != null)
                    OutlinedButton.icon(
                      onPressed: () => _exportSaved(widget.onExport),
                      icon: const Icon(Icons.file_download_outlined),
                      label: const Text('Export / WhatsApp'),
                    ),
                  if (widget.onDelete != null)
                    TextButton.icon(
                      onPressed: _delete,
                      icon: const Icon(Icons.delete_outline),
                      label: const Text('Delete note'),
                    ),
                ],
              ),
              const SizedBox(height: 12),
            ],
            if (_transcriptCtrl.text.isEmpty && !widget.canTranscribe)
              Padding(
                padding: const EdgeInsets.all(8),
                child: Text(
                  widget.transcribeUnavailableReason.isEmpty
                      ? 'Transcription is off. Open Settings to choose a provider.'
                      : widget.transcribeUnavailableReason,
                ),
              ),
            if (_transcriptCtrl.text.isNotEmpty || widget.canTranscribe)
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'Transcript',
                        style: Theme.of(context).textTheme.titleSmall,
                      ),
                      const SizedBox(height: 8),
                      if (_transcriptCtrl.text.isEmpty && widget.canTranscribe)
                        FilledButton.tonalIcon(
                          onPressed: _busy ? null : _transcribe,
                          icon: _busy
                              ? const SizedBox(
                                  width: 18,
                                  height: 18,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                  ),
                                )
                              : const Icon(Icons.text_fields),
                          label: Text(
                            _busy ? 'Transcribing...' : 'Transcribe now',
                          ),
                        )
                      else if (_transcriptCtrl.text.isEmpty)
                        Text(
                          widget.transcribeUnavailableReason.isEmpty
                              ? 'Transcription is off. Open Settings to choose a provider.'
                              : widget.transcribeUnavailableReason,
                        )
                      else ...[
                        if (n.speakersSeparated == false)
                          const Padding(
                            padding: EdgeInsets.only(bottom: 8),
                            child: Text(
                              'Speakers were not separated for this recording.',
                            ),
                          ),
                        if (n.speakersSeparated == true)
                          const Padding(
                            padding: EdgeInsets.only(bottom: 8),
                            child: Text(
                              'Person labels are estimates. Check them against the recording.',
                            ),
                          ),
                        TextField(
                          controller: _transcriptCtrl,
                          maxLines: null,
                          decoration: const InputDecoration(
                            hintText: 'Transcript',
                            border: OutlineInputBorder(),
                          ),
                          onChanged: (_) => setState(() {}),
                        ),
                        if (n.isEdited ||
                            (_transcriptCtrl.text.trim() !=
                                n.originalTranscript)) ...[
                          const SizedBox(height: 8),
                          Wrap(
                            spacing: 8,
                            crossAxisAlignment: WrapCrossAlignment.center,
                            children: [
                              const Chip(
                                avatar: Icon(Icons.edit, size: 16),
                                label: Text('Edited - original transcript kept'),
                              ),
                              TextButton(
                                onPressed: () => setState(
                                  () => _showOriginal = !_showOriginal,
                                ),
                                child: Text(
                                  _showOriginal
                                      ? 'Hide original'
                                      : 'View original',
                                ),
                              ),
                            ],
                          ),
                          if (_showOriginal)
                            Container(
                              width: double.infinity,
                              margin: const EdgeInsets.only(top: 8),
                              padding: const EdgeInsets.all(12),
                              decoration: BoxDecoration(
                                color: Theme.of(context)
                                    .colorScheme
                                    .surfaceContainerHighest,
                                borderRadius: BorderRadius.circular(8),
                              ),
                              child: Text(n.originalTranscript),
                            ),
                        ],
                      ],
                    ],
                  ),
                ),
              ),
            const SizedBox(height: 12),
            Card(
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Anything missing?',
                      style: Theme.of(context).textTheme.titleSmall,
                    ),
                    const SizedBox(height: 8),
                    TextField(
                      controller: _detailsCtrl,
                      maxLines: null,
                      decoration: const InputDecoration(
                        hintText: 'Add details the recording missed - names, quantities, rates...',
                        border: OutlineInputBorder(),
                      ),
                      onChanged: (_) => setState(() {}),
                    ),
                  ],
                ),
              ),
            ),
            if (suggestions.isNotEmpty) ...[
              const SizedBox(height: 12),
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'Dates mentioned',
                        style: Theme.of(context).textTheme.titleSmall,
                      ),
                      const SizedBox(height: 4),
                      const Text(
                        'These come from the recording and may not be appointments. Nothing is added to Google Calendar unless you tap Add and confirm it there.',
                      ),
                      const SizedBox(height: 8),
                      for (final s in suggestions)
                        Padding(
                          padding: const EdgeInsets.only(top: 8),
                          child: Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              const Padding(
                                padding: EdgeInsets.only(top: 2, right: 8),
                                child: Icon(Icons.event, size: 20),
                              ),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      s.hasTime
                                          ? DateFormat('EEE d MMM yyyy, h:mm a')
                                                .format(s.date)
                                          : '${DateFormat('EEE d MMM yyyy').format(s.date)} (all day - no time was mentioned)',
                                      style: const TextStyle(
                                        fontWeight: FontWeight.w500,
                                      ),
                                    ),
                                    Text(
                                      '${s.isDeadline ? 'Mentioned as a deadline - ' : ''}"${s.snippet}"',
                                      maxLines: 2,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(fontSize: 13),
                                    ),
                                  ],
                                ),
                              ),
                              TextButton(
                                onPressed: () => _addToCalendar(s),
                                child: const Text('Add'),
                              ),
                            ],
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ],
            const SizedBox(height: 20),
            FilledButton.icon(
              onPressed: _saveAndClose,
              icon: const Icon(Icons.check),
              label: const Text('Save note'),
            ),
          ],
        ),
      ),
    );
  }
}
