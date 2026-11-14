import 'package:flutter/foundation.dart';

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:intl/intl.dart';

import 'fn_theme.dart';
import 'pages/field_context_card.dart';
import 'pages/speaker_card.dart';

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
  final ValueListenable<int>? speechUpdates;
  final Future<void> Function()? onPauseSpeech;
  final Future<void> Function()? onCancelSpeech;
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

  /// Schedules / clears the note's reminder. Injectable so tests never
  /// touch the notification plugin. The parent owns persistence.
  final Future<bool> Function(DateTime when)? onSetReminder;
  final Future<void> Function()? onClearReminder;

  /// Hands the visit to the phone's calendar app (INSERT intent: the user
  /// reviews and confirms there). Injectable for tests; null hides the card.
  final Future<bool> Function()? onAddToCalendar;

  const ReviewScreen({
    super.key,
    required this.note,
    required this.canTranscribe,
    this.transcribeUnavailableReason = '',
    this.onPauseSpeech,
    this.speechUpdates,
    this.onCancelSpeech,
    this.onTranscribe,
    required this.onSaved,
    this.onShareAudio,
    this.onSaveCopyAudio,
    this.debugDisablePlayback = false,
    this.onExport,
    this.onDelete,
    this.onSetReminder,
    this.onClearReminder,
    this.onAddToCalendar,
  });

  @override
  State<ReviewScreen> createState() => _ReviewScreenState();
}

class _ReviewScreenState extends State<ReviewScreen> {
  late final TextEditingController _transcriptCtrl;
  late final TextEditingController _detailsCtrl;
  bool get _canTranscribe =>
      widget.canTranscribe &&
      !widget.note.speechJobCanceled &&
      (!widget.note.speechJobProvider.startsWith('whisper-') || _audioKept);
  bool _busy = false;
  bool _calendarBusy = false;
  bool _allowClose = false;
  late String _loadedTranscript;
  late String _loadedDetails;
  bool _showOriginal = false;
  bool _editingTranscript = false;

  /// True only when the audio file is actually on the phone right now -
  /// drives the "Original audio kept" label so it can never contradict a
  /// missing-recording state.
  bool get _audioKept {
    try {
      final p = widget.note.audioPath;
      final f = File(p);
      return p.isNotEmpty && f.existsSync() && f.lengthSync() > 0;
    } catch (_) {
      return false;
    }
  }

  /// Parses the backend's speaker-labelled transcript format
  /// ("Person 1: ..." lines, Deepgram diarization via the family service).
  /// Returns null when the transcript is not fully in that shape - then the
  /// plain editable view is used instead.
  List<(String, String)>? get _speakerEntries {
    if (widget.note.speakersSeparated != true) return null;
    final lines = _transcriptCtrl.text
        .split('\n')
        .map((l) => l.trim())
        .where((l) => l.isNotEmpty)
        .toList();
    if (lines.isEmpty) return null;
    final re = RegExp(r'^(Person \d+)\s*[:.]\s*(.+)$');
    final out = <(String, String)>[];
    for (final l in lines) {
      final m = re.firstMatch(l);
      if (m == null) return null;
      out.add((m.group(1)!, m.group(2)!));
    }
    return out;
  }

  @override
  void initState() {
    super.initState();
    widget.speechUpdates?.addListener(_speechChanged);
    _loadedTranscript = widget.note.transcript;
    _loadedDetails = widget.note.details;
    _transcriptCtrl = TextEditingController(text: widget.note.transcript);
    _detailsCtrl = TextEditingController(text: widget.note.details);
  }

  void _speechChanged() {
    if (!mounted) return;
    if (_transcriptCtrl.text == _loadedTranscript &&
        widget.note.transcript != _loadedTranscript) {
      _loadedTranscript = widget.note.transcript;
      _transcriptCtrl.text = _loadedTranscript;
    }
    setState(() {});
  }

  @override
  void didUpdateWidget(covariant ReviewScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.speechUpdates != widget.speechUpdates) {
      oldWidget.speechUpdates?.removeListener(_speechChanged);
      widget.speechUpdates?.addListener(_speechChanged);
    }
  }

  @override
  void dispose() {
    widget.speechUpdates?.removeListener(_speechChanged);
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
        widget.note.applySpeechResult(
          text: result.text,
          engine: result.engine,
          provider: result.providerId,
          language: result.requestedLanguage,
          speakers: result.speakersSeparated,
          timing: result.timedTranscript,
        );
        _transcriptCtrl.text = result.text;
        _loadedTranscript = result.text;
      });
      await widget.onSaved();
      _snack('Transcript added. Check it and fix anything wrong below.');
    } else if (result.status == TranscriptionStatus.pending) {
      setState(() {});
      _snack(
        result.error ??
            'Sent for transcription. Return to Notes to check the result.',
      );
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

  Future<void> _pickReminder() async {
    if (widget.onSetReminder == null) return;
    final now = DateTime.now();
    final choice = await showModalBottomSheet<String>(
      context: context,
      backgroundColor: FnColors.card,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const SizedBox(height: 8),
            ListTile(
              leading: const Icon(Icons.schedule, color: FnColors.primary),
              title: const Text('In 1 hour'),
              onTap: () => Navigator.of(ctx).pop('hour'),
            ),
            ListTile(
              leading: const Icon(
                Icons.wb_sunny_outlined,
                color: FnColors.primary,
              ),
              title: const Text('Tomorrow, 9:00 AM'),
              onTap: () => Navigator.of(ctx).pop('tomorrow'),
            ),
            ListTile(
              leading: const Icon(
                Icons.event_outlined,
                color: FnColors.primary,
              ),
              title: const Text('Pick date & time'),
              onTap: () => Navigator.of(ctx).pop('pick'),
            ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
    if (choice == null || !mounted) return;
    DateTime when;
    if (choice == 'hour') {
      when = now.add(const Duration(hours: 1));
    } else if (choice == 'tomorrow') {
      final t = now.add(const Duration(days: 1));
      when = DateTime(t.year, t.month, t.day, 9);
    } else {
      final date = await showDatePicker(
        context: context,
        initialDate: now,
        firstDate: now,
        lastDate: now.add(const Duration(days: 365)),
      );
      if (date == null || !mounted) return;
      final time = await showTimePicker(
        context: context,
        initialTime: TimeOfDay.fromDateTime(now),
      );
      if (time == null || !mounted) return;
      when = DateTime(date.year, date.month, date.day, time.hour, time.minute);
      if (!when.isAfter(now)) {
        _snack('Pick a time in the future for the reminder.');
        return;
      }
    }
    final ok = await widget.onSetReminder!(when);
    if (!mounted) return;
    if (ok) {
      setState(() => widget.note.reminderAt = when);
      _snack('Reminder set for ${DateFormat('d MMM, h:mm a').format(when)}.');
    } else {
      _snack('The reminder could not be set. Nothing was scheduled.');
    }
  }

  Future<void> _reviewInCalendar() async {
    if (_calendarBusy) return;
    setState(() => _calendarBusy = true);
    try {
      if (!await _persistEdits() || !mounted) return;
      final ok = await widget.onAddToCalendar!.call();
      if (!mounted || ok) return;
      _snack('No calendar app answered. The note is unchanged.');
    } finally {
      if (mounted) setState(() => _calendarBusy = false);
    }
  }

  Future<void> _clearReminder() async {
    await widget.onClearReminder?.call();
    if (!mounted) return;
    setState(() => widget.note.reminderAt = null);
    _snack('Reminder cancelled.');
  }

  Future<void> _openNoteTools({required bool speakers}) async {
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      backgroundColor: FnColors.background,
      builder: (c) => ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.sizeOf(c).height * .88,
        ),
        child: SingleChildScrollView(
          padding: EdgeInsets.fromLTRB(
            12,
            8,
            12,
            MediaQuery.viewInsetsOf(c).bottom + 20,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      speakers ? 'Speaker labels' : 'Photos & place',
                      style: FnText.heading,
                    ),
                  ),
                  IconButton(
                    onPressed: () => Navigator.pop(c),
                    tooltip: 'Close',
                    icon: const Icon(Icons.close),
                  ),
                ],
              ),
              speakers
                  ? SpeakerCard(note: widget.note, onSaved: widget.onSaved)
                  : FieldContextCard(
                      note: widget.note,
                      onSaved: widget.onSaved,
                    ),
            ],
          ),
        ),
      ),
    );
    if (mounted) setState(() {});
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
    final hasDuration = n.durationSec > 0;
    final meta = [
      DateFormat('EEEE, d MMMM').format(n.createdAt),
      DateFormat('h:mm a').format(n.createdAt),
      if (hasDuration) '${n.durationSec ~/ 60} min ${n.durationSec % 60} sec',
    ].join(' - ');
    return PopScope(
      canPop: _allowClose || !_dirty,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _confirmDiscard();
      },
      child: Scaffold(
        backgroundColor: FnColors.background,
        appBar: AppBar(
          backgroundColor: FnColors.background,
          surfaceTintColor: Colors.transparent,
          leading: IconButton(
            icon: const Icon(Icons.chevron_left, size: 28),
            tooltip: 'Back to notes',
            onPressed: () => Navigator.of(context).maybePop(),
          ),
          title: const Text('Field visit note', style: FnText.title),
          actions: [
            TextButton(
              onPressed: _saveAndClose,
              child: const Text(
                'Save',
                style: TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w700,
                  color: FnColors.primary,
                ),
              ),
            ),
            const SizedBox(width: 8),
          ],
        ),
        body: ListView(
          padding: const EdgeInsets.fromLTRB(20, 4, 20, 32),
          children: [
            Text(
              '${n.type} - ${DateFormat('h:mm a').format(n.createdAt)}',
              style: FnText.heading,
            ),
            const SizedBox(height: 4),
            Text(meta, style: FnText.caption),
            const SizedBox(height: 16),
            _SectionCard(
              title: 'Recording',
              // Bound to the actual file: never claim audio is kept when
              // it is missing from the phone.
              trailing: _audioKept ? 'Original audio kept' : null,
              child: RecordingPlayerCard(
                audioPath: n.audioPath,
                expectedDuration: Duration(seconds: n.durationSec),
                onShare: widget.onShareAudio == null
                    ? null
                    : () => _exportSaved(widget.onShareAudio),
                onSaveCopy: widget.onSaveCopyAudio,
                debugDisablePlayback: widget.debugDisablePlayback,
              ),
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 4,
              children: [
                OutlinedButton.icon(
                  style: OutlinedButton.styleFrom(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 10,
                    ),
                    side: const BorderSide(color: FnColors.sand),
                    backgroundColor: FnColors.card,
                  ),
                  onPressed: () => _openNoteTools(speakers: false),
                  icon: const Icon(Icons.photo_camera_outlined, size: 18),
                  label: Text(
                    n.photos.isEmpty
                        ? 'Photos & place'
                        : 'Photos (${n.photos.length}) & place',
                  ),
                ),
                OutlinedButton.icon(
                  style: OutlinedButton.styleFrom(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 10,
                    ),
                    side: const BorderSide(color: FnColors.sand),
                    backgroundColor: FnColors.card,
                  ),
                  onPressed: () => _openNoteTools(speakers: true),
                  icon: const Icon(Icons.record_voice_over_outlined, size: 18),
                  label: const Text('Speaker labels'),
                ),
              ],
            ),
            if (_transcriptCtrl.text.isNotEmpty) ...[
              const SizedBox(height: 12),
              _SectionCard(
                title: 'Speech source',
                child: ExpansionTile(
                  tilePadding: EdgeInsets.zero,
                  title: Text(
                    n.transcriptionEngine.isEmpty
                        ? 'Engine unknown (older result)'
                        : n.transcriptionEngine,
                    style: FnText.body,
                  ),
                  subtitle: const Text(
                    'AI output - check against your audio',
                    style: FnText.caption,
                  ),
                  children: [
                    Text(
                      'Provider: ${n.transcriptionProvider.isEmpty ? "Unknown" : n.transcriptionProvider}\n'
                      'Language setting: ${n.transcriptionLanguage}. This is not a verified detected language.',
                      style: FnText.body,
                    ),
                  ],
                ),
              ),
            ],
            if (n.speechProgress.isNotEmpty) ...[
              const SizedBox(height: 12),
              _SectionCard(
                title: 'Speech processing progress',
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      n.speechJobProvider.startsWith('whisper-') && !_audioKept
                          ? 'Original recording is missing. Local progress cannot resume without it.'
                          : n.speechProgress,
                      style: FnText.body,
                    ),
                    if (n.speechPartialTranscript.isNotEmpty)
                      ExpansionTile(
                        title: const Text('Completed sections - partial draft'),
                        children: [SelectableText(n.speechPartialTranscript)],
                      ),
                    if (widget.onPauseSpeech != null && !n.speechJobCanceled)
                      TextButton(
                        onPressed: () async {
                          await widget.onPauseSpeech!();
                          if (mounted) setState(() {});
                        },
                        child: const Text('Pause remaining transcription'),
                      ),
                    if (widget.onCancelSpeech != null && !n.speechJobCanceled)
                      TextButton(
                        onPressed: () async {
                          await widget.onCancelSpeech!();
                          if (mounted) setState(() {});
                        },
                        child: const Text('Cancel remaining transcription'),
                      ),
                  ],
                ),
              ),
            ],
            if (n.previousGeneratedSummaries.isNotEmpty) ...[
              const SizedBox(height: 12),
              _SectionCard(
                title: 'Earlier unverified AI drafts',
                trailing: 'Not from the current transcript',
                child: Text(
                  n.previousGeneratedSummaries.join('\n\n'),
                  style: FnText.body,
                ),
              ),
            ],
            if (n.summary.trim().isNotEmpty) ...[
              const SizedBox(height: 12),
              _SectionCard(
                title: 'Unverified AI draft',
                trailing: 'May contain invented details',
                child: Text(n.summary, style: FnText.body),
              ),
            ],
            if (_transcriptCtrl.text.isEmpty && !_canTranscribe) ...[
              const SizedBox(height: 12),
              _SectionCard(
                title: 'Draft transcript',
                child: Text(
                  n.speechJobCanceled
                      ? 'Remaining transcription was canceled. Completed sections and original audio are kept.'
                      : widget.transcribeUnavailableReason.isEmpty
                      ? 'Transcription is off. Open Settings to choose a provider.'
                      : widget.transcribeUnavailableReason,
                  style: FnText.body,
                ),
              ),
            ],
            if (_transcriptCtrl.text.isNotEmpty || _canTranscribe) ...[
              const SizedBox(height: 12),
              _SectionCard(
                title: 'Draft transcript',
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (_transcriptCtrl.text.isEmpty && _canTranscribe)
                      FilledButton.tonalIcon(
                        style: FilledButton.styleFrom(
                          backgroundColor: FnColors.badgeBg,
                          foregroundColor: FnColors.primary,
                        ),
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
                          _busy
                              ? 'Transcribing...'
                              : n.speechProgress.isNotEmpty
                              ? 'Check or resume speech job'
                              : 'Transcribe now',
                        ),
                      )
                    else if (_transcriptCtrl.text.isEmpty)
                      Text(
                        n.speechJobCanceled
                            ? 'Remaining transcription was canceled. Completed sections and original audio are kept.'
                            : widget.transcribeUnavailableReason.isEmpty
                            ? 'Transcription is off. Open Settings to choose a provider.'
                            : widget.transcribeUnavailableReason,
                        style: FnText.body,
                      )
                    else ...[
                      if (n.speakersSeparated == false)
                        const Padding(
                          padding: EdgeInsets.only(bottom: 8),
                          child: Text(
                            'Speakers were not separated for this recording.',
                            style: FnText.caption,
                          ),
                        ),
                      if (n.speakersSeparated == true)
                        const Padding(
                          padding: EdgeInsets.only(bottom: 8),
                          child: Text(
                            'Person labels are estimates. Check them against the recording.',
                            style: FnText.caption,
                          ),
                        ),
                      if (_speakerEntries != null && !_editingTranscript) ...[
                        for (final e in _speakerEntries!)
                          Padding(
                            padding: const EdgeInsets.only(bottom: 10),
                            child: Row(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Container(
                                  width: 72,
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 8,
                                    vertical: 4,
                                  ),
                                  decoration: BoxDecoration(
                                    color: FnColors.badgeBg,
                                    borderRadius: BorderRadius.circular(999),
                                  ),
                                  child: Text(
                                    e.$1,
                                    style: const TextStyle(
                                      fontSize: 12,
                                      fontWeight: FontWeight.w700,
                                      color: FnColors.primary,
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 10),
                                Expanded(
                                  child: Padding(
                                    padding: const EdgeInsets.only(top: 4),
                                    child: Text(e.$2, style: FnText.body),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        Align(
                          alignment: Alignment.centerLeft,
                          child: TextButton.icon(
                            onPressed: () =>
                                setState(() => _editingTranscript = true),
                            icon: const Icon(Icons.edit_outlined, size: 18),
                            label: const Text('Correct it'),
                            style: TextButton.styleFrom(
                              foregroundColor: FnColors.primary,
                            ),
                          ),
                        ),
                      ] else
                        TextField(
                          controller: _transcriptCtrl,
                          maxLines: null,
                          style: FnText.body,
                          decoration: InputDecoration(
                            hintText: 'Transcript',
                            filled: true,
                            fillColor: FnColors.chipBg,
                            border: OutlineInputBorder(
                              borderRadius: BorderRadius.circular(14),
                              borderSide: BorderSide.none,
                            ),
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
                              backgroundColor: FnColors.chipBg,
                              side: BorderSide.none,
                            ),
                            TextButton(
                              onPressed: () => setState(
                                () => _showOriginal = !_showOriginal,
                              ),
                              child: Text(
                                _showOriginal
                                    ? 'Hide original'
                                    : 'View original',
                                style: const TextStyle(color: FnColors.primary),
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
                              color: FnColors.chipBg,
                              borderRadius: BorderRadius.circular(12),
                            ),
                            child: Text(
                              n.originalTranscript,
                              style: FnText.caption,
                            ),
                          ),
                      ],
                    ],
                  ],
                ),
              ),
            ],
            const SizedBox(height: 12),
            _SectionCard(
              title: 'Added details',
              child: TextField(
                controller: _detailsCtrl,
                maxLines: null,
                style: FnText.body,
                decoration: InputDecoration(
                  hintText: 'Add details the recording missed - names, quantities, rates...',
                  hintStyle: const TextStyle(color: FnColors.faint),
                  filled: true,
                  fillColor: FnColors.chipBg,
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(14),
                    borderSide: BorderSide.none,
                  ),
                ),
                onChanged: (_) => setState(() {}),
              ),
            ),
            if (suggestions.isNotEmpty) ...[
              const SizedBox(height: 12),
              _SectionCard(
                title: 'Dates mentioned',
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      'These come from the recording and may not be appointments. Nothing is added to Google Calendar unless you tap Add and confirm it there.',
                      style: FnText.caption,
                    ),
                    const SizedBox(height: 8),
                    for (final sg in suggestions)
                      Padding(
                        padding: const EdgeInsets.only(top: 8),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            const Padding(
                              padding: EdgeInsets.only(top: 2, right: 8),
                              child: Icon(
                                Icons.event,
                                size: 20,
                                color: FnColors.primary,
                              ),
                            ),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    sg.hasTime
                                        ? DateFormat('EEE d MMM yyyy, h:mm a')
                                              .format(sg.date)
                                        : '${DateFormat('EEE d MMM yyyy').format(sg.date)} (all day - no time was mentioned)',
                                    style: const TextStyle(
                                      fontWeight: FontWeight.w600,
                                      color: FnColors.ink,
                                    ),
                                  ),
                                  Text(
                                    '${sg.isDeadline ? 'Mentioned as a deadline - ' : ''}"${sg.snippet}"',
                                    maxLines: 2,
                                    overflow: TextOverflow.ellipsis,
                                    style: FnText.caption,
                                  ),
                                ],
                              ),
                            ),
                            TextButton(
                              onPressed: () => _addToCalendar(sg),
                              child: const Text(
                                'Add',
                                style: TextStyle(
                                  fontWeight: FontWeight.w700,
                                  color: FnColors.primary,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                  ],
                ),
              ),
            ],

            if (widget.onSetReminder != null) ...[
              const SizedBox(height: 12),
              _SectionCard(
                title: 'Reminder',
                child: n.reminderAt == null
                    ? InkWell(
                        borderRadius: BorderRadius.circular(12),
                        onTap: _pickReminder,
                        child: const Padding(
                          padding: EdgeInsets.symmetric(vertical: 6),
                          child: Row(
                            children: [
                              Icon(
                                Icons.notifications_outlined,
                                color: FnColors.primary,
                                size: 20,
                              ),
                              SizedBox(width: 10),
                              Expanded(
                                child: Text(
                                  'Remind me about this note',
                                  style: FnText.body,
                                ),
                              ),
                              Icon(Icons.chevron_right, color: FnColors.muted),
                            ],
                          ),
                        ),
                      )
                    : Row(
                        children: [
                          const Icon(
                            Icons.notifications_active_outlined,
                            color: FnColors.primary,
                            size: 20,
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Text(
                              n.reminderAt!.isAfter(DateTime.now())
                                  ? 'Reminder set for ${DateFormat('d MMM, h:mm a').format(n.reminderAt!)}'
                                  : 'Reminder was due ${DateFormat('d MMM, h:mm a').format(n.reminderAt!)} (overdue)',
                              style: FnText.body,
                            ),
                          ),
                          TextButton(
                            onPressed: _clearReminder,
                            child: Text(
                              n.reminderAt!.isAfter(DateTime.now())
                                  ? 'Cancel'
                                  : 'Dismiss',
                            ),
                          ),
                        ],
                      ),
              ),
            ],
            if (widget.onAddToCalendar != null) ...[
              const SizedBox(height: 12),
              SizedBox(
                width: double.infinity,
                child: OutlinedButton.icon(
                  style: OutlinedButton.styleFrom(
                    foregroundColor: FnColors.primary,
                    side: const BorderSide(color: FnColors.sand),
                    backgroundColor: FnColors.card,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(14),
                    ),
                    padding: const EdgeInsets.symmetric(vertical: 14),
                  ),
                  onPressed: _calendarBusy ? null : _reviewInCalendar,
                  icon: const Icon(Icons.event_outlined),
                  label: const Text('Log this visit in Calendar'),
                ),
              ),
            ],
            if (widget.onExport != null || widget.onDelete != null) ...[
              const SizedBox(height: 12),
              Row(
                children: [
                  if (widget.onExport != null)
                    Expanded(
                      child: OutlinedButton.icon(
                        style: OutlinedButton.styleFrom(
                          foregroundColor: FnColors.primary,
                          side: const BorderSide(color: FnColors.sand),
                          backgroundColor: FnColors.card,
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(14),
                          ),
                          padding: const EdgeInsets.symmetric(vertical: 14),
                        ),
                        onPressed: () => _exportSaved(widget.onExport),
                        icon: const Icon(Icons.file_download_outlined),
                        label: const Text('Export / WhatsApp'),
                      ),
                    ),
                  if (widget.onExport != null && widget.onDelete != null)
                    const SizedBox(width: 10),
                  if (widget.onDelete != null)
                    Expanded(
                      child: OutlinedButton.icon(
                        style: OutlinedButton.styleFrom(
                          foregroundColor: const Color(0xFFB0402F),
                          side: const BorderSide(color: FnColors.sand),
                          backgroundColor: FnColors.card,
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(14),
                          ),
                          padding: const EdgeInsets.symmetric(vertical: 14),
                        ),
                        onPressed: _delete,
                        icon: const Icon(Icons.delete_outline),
                        label: const Text('Delete note'),
                      ),
                    ),
                ],
              ),
            ],
            const SizedBox(height: 20),
            FilledButton.icon(
              style: FilledButton.styleFrom(
                backgroundColor: FnColors.primary,
                padding: const EdgeInsets.symmetric(vertical: 16),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(16),
                ),
              ),
              onPressed: _saveAndClose,
              icon: const Icon(Icons.check),
              label: const Text(
                'Save note',
                style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _SectionCard extends StatelessWidget {
  const _SectionCard({required this.title, required this.child, this.trailing});

  final String title;
  final String? trailing;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Container(
      decoration: BoxDecoration(
        color: FnColors.card,
        borderRadius: BorderRadius.circular(20),
      ),
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Text(
                title,
                style: const TextStyle(
                  fontSize: 15,
                  fontWeight: FontWeight.w700,
                  color: FnColors.deepGreen,
                ),
              ),
              const Spacer(),
              if (trailing != null)
                Text(
                  trailing!,
                  style: const TextStyle(fontSize: 12, color: FnColors.faint),
                ),
            ],
          ),
          const SizedBox(height: 10),
          Material(type: MaterialType.transparency, child: child),
        ],
      ),
    );
  }
}
