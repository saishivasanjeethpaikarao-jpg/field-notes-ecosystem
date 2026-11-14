import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import '../note.dart';
import '../fn_theme.dart';
import '../speaker_models.dart';
import '../speaker_native.dart';
import '../speaker_job.dart';

class SpeakerCard extends StatefulWidget {
  const SpeakerCard({super.key, required this.note, required this.onSaved});
  final Note note;
  final Future<void> Function() onSaved;
  @override
  State<SpeakerCard> createState() => _SpeakerCardState();
}

class _SpeakerCardState extends State<SpeakerCard> with WidgetsBindingObserver {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused && busy) {
      stopped = true;
      if (mounted)
        setState(() => progress = 'Pausing while app is in background...');
    }
  }

  bool busy = false, stopped = false;
  String progress = '';
  int visibleTurns = 30;
  final models = SpeakerModels();
  @override
  void dispose() {
    stopped = true;
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  void message(String s) {
    if (mounted)
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(s)));
  }

  Future<void> start() async {
    if (busy) return;
    final ready = await models.ready();
    if (!mounted) return;
    final yes = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('Analyze voices on this phone?'),
        content: Text(
          '${ready ? "" : "Downloads about 45 MB of public speaker models first. Wi-Fi is recommended. "}Audio stays on this phone. Separate voice groups are draft estimates, not people’s identities. Similar voices, background noise and overlapping speech can be wrong. Your original transcript stays unchanged. Keep the app open; you can pause and resume.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(c, true),
            child: Text(ready ? 'Analyze voices' : 'Download & analyze'),
          ),
        ],
      ),
    );
    if (yes != true || !mounted) return;
    setState(() {
      busy = true;
      stopped = false;
      progress = 'Preparing on-device analysis...';
    });
    Directory? progressDirectory;
    final sourcePath = widget.note.audioPath;
    try {
      if (!ready)
        await models.download((received, total) {
          if (mounted)
            setState(
              () => progress =
                  'Downloading speaker models: ${(100 * received / total).clamp(0, 100).round()}%',
            );
        });
      if (stopped || !mounted) return;
      await models.verify();
      final (a, b) = await models.paths();
      final docs = await getApplicationDocumentsDirectory();
      progressDirectory = Directory('${docs.path}/speaker-progress');
      final spans = await analyzeNativeSpeakers(
        path: widget.note.audioPath,
        segmentation: a,
        embedding: b,
        checkpoints: progressDirectory,
        onProgress: (done, total) async {
          if (stopped ||
              !mounted ||
              !await File(widget.note.audioPath).exists())
            return false;
          setState(() => progress = 'Analyzing voices: part $done of $total');
          return true;
        },
      );
      if (stopped || !mounted) return;
      final n = widget.note,
          previous = n.speakerSpans,
          version = n.speakerAnalysisVersion;
      n.speakerSpans = spans;
      n.speakerAnalysisVersion = 'on-device-voice-v1-experimental';
      try {
        await widget.onSaved();
      } catch (_) {
        n.speakerSpans = previous;
        n.speakerAnalysisVersion = version;
        rethrow;
      }
      message(
        'Draft voice groups saved. Check them against the audio; uncertain speech is left unassigned.',
      );
    } catch (_) {
      message(
        'Speaker analysis did not finish. Progress is kept for retry; audio and transcript are unchanged.',
      );
    } finally {
      if (progressDirectory != null && !await File(sourcePath).exists()) {
        await discardSpeakerProgress(sourcePath, progressDirectory);
      }
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> licenses() async {
    final a = await rootBundle.loadString(
          'assets/licenses/pyannote-segmentation.txt',
        ),
        b = await rootBundle.loadString('assets/licenses/titanet-small.txt');
    if (!mounted) return;
    showDialog<void>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('Speaker model licenses'),
        content: SingleChildScrollView(
          child: SelectableText('pyannote segmentation\n$a\n\n$b'),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c),
            child: const Text('Close'),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final n = widget.note, spans = n.speakerSpans;
    final labels = spans
        .where((s) => s.speaker != null)
        .map((s) => s.speaker)
        .toSet();
    final labelled = spans.isEmpty
        ? null
        : conversationTurns(n.originalTranscript, n.timedTranscript, spans);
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
            const Text('Conversation', style: FnText.title),
            const SizedBox(height: 8),
            Text(
              spans.isEmpty
                  ? 'Keep your Cloudflare transcript. Add draft voice labels here with on-phone analysis. No second cloud AI call.'
                  : '${labels.length} draft voice group(s). Check against the audio; labels are estimates.',
            ),
            if (spans.isNotEmpty) ...[
              const SizedBox(height: 12),
              if (labelled != null) ...[
                const Text(
                  'Original words, with draft voice labels',
                  style: FnText.caption,
                ),
                if (n.transcript != n.originalTranscript)
                  const Padding(
                    padding: EdgeInsets.only(top: 6, bottom: 8),
                    child: Text(
                      'Your corrected transcript is kept below. Voice labels refer to the original words, not your edits.',
                      style: FnText.caption,
                    ),
                  ),
                for (final turn in labelled.take(visibleTurns))
                  Padding(
                    padding: const EdgeInsets.only(top: 12),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Wrap(
                          spacing: 12,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: [
                            Text(
                              turn.label,
                              style: const TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w700,
                                color: FnColors.primary,
                              ),
                            ),
                            Text(_time(turn.start), style: FnText.caption),
                          ],
                        ),
                        const SizedBox(height: 6),
                        Container(
                          width: double.infinity,
                          padding: const EdgeInsets.all(12),
                          decoration: BoxDecoration(
                            color: turn.label == 'Person 2'
                                ? FnColors.badgeBg
                                : FnColors.chipBg,
                            borderRadius: BorderRadius.circular(14),
                          ),
                          child: SelectableText(
                            turn.text,
                            style: FnText.body.copyWith(
                              fontFamilyFallback: const [
                                'NotoSansTelugu',
                                'NotoSansDevanagari',
                              ],
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
              ] else ...[
                const Text('Voice timeline', style: FnText.heading),
                const SizedBox(height: 6),
                const Text(
                  'This note has no matching transcript timecodes. These are audio times only; words have not been assigned to people.',
                  style: FnText.caption,
                ),
                for (final span in spans.take(visibleTurns))
                  ListTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    title: Text(span.label),
                    subtitle: Text('${_time(span.start)} - ${_time(span.end)}'),
                  ),
              ],
            ],
            if ((labelled?.length ?? spans.length) > visibleTurns)
              TextButton(
                onPressed: () => setState(() => visibleTurns += 30),
                child: Text(
                  'Show more conversation (${(labelled?.length ?? spans.length) - visibleTurns} remaining)',
                ),
              ),
            if (busy) ...[
              const SizedBox(height: 8),
              const LinearProgressIndicator(),
              Text(progress),
              TextButton(
                onPressed: () {
                  stopped = true;
                  setState(
                    () => progress = 'Pausing after the current part...',
                  );
                },
                child: const Text('Pause analysis'),
              ),
            ] else
              Wrap(
                spacing: 8,
                children: [
                  TextButton.icon(
                    onPressed: audioAvailable(n) && n.audioPath.endsWith('.wav')
                        ? start
                        : null,
                    icon: const Icon(Icons.record_voice_over_outlined),
                    label: Text(
                      spans.isEmpty
                          ? 'Add speaker labels'
                          : 'Analyze voices again',
                    ),
                  ),
                  TextButton(
                    onPressed: licenses,
                    child: const Text('About voice analysis'),
                  ),
                ],
              ),
            if (!audioAvailable(n) || !n.audioPath.endsWith('.wav'))
              const Text(
                'Speaker analysis needs the original 16 kHz WAV on this phone.',
              ),
          ],
        ),
      ),
    );
  }

  String _time(double seconds) {
    final s = seconds.floor();
    return '${s ~/ 3600}:${(s % 3600 ~/ 60).toString().padLeft(2, '0')}:${(s % 60).toString().padLeft(2, '0')}';
  }
}
