import 'dart:async';
import 'dart:io';

import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/material.dart';

import 'main.dart' show formatDuration;

/// Plays a note's original recording, right where the note is reviewed.
///
/// Honesty rules this widget keeps:
/// - If the audio file is gone from the phone, it says so in words instead of
///   showing a play button that could never work.
/// - The player is created lazily on the first tap, so opening a note never
///   touches the audio platform channel before the user asks to listen.
/// - [debugDisablePlayback] is the test seam: widget tests assert the
///   controls exist without touching the platform audio channel.
class RecordingPlayerCard extends StatefulWidget {
  const RecordingPlayerCard({
    super.key,
    required this.audioPath,
    this.expectedDuration,
    this.onShare,
    this.onSaveCopy,
    this.debugDisablePlayback = false,
  });

  final String audioPath;

  /// The duration recorded at stop time, shown until the player reports the
  /// real one from the file itself.
  final Duration? expectedDuration;

  /// Share the recording (and note text) through the system share sheet.
  final VoidCallback? onShare;

  /// Save a copy of the recording to a place the user picks (Downloads etc).
  final VoidCallback? onSaveCopy;

  /// Tests set this so no platform audio channel is touched.
  final bool debugDisablePlayback;

  @override
  State<RecordingPlayerCard> createState() => _RecordingPlayerCardState();
}

class _RecordingPlayerCardState extends State<RecordingPlayerCard> {
  AudioPlayer? _player;
  StreamSubscription<Duration>? _posSub;
  StreamSubscription<Duration>? _durSub;
  StreamSubscription<PlayerState>? _stateSub;
  bool _playing = false;
  Duration _position = Duration.zero;
  Duration? _duration;

  bool get _filePresent {
    try {
      final f = File(widget.audioPath);
      return widget.audioPath.isNotEmpty &&
          f.existsSync() &&
          f.lengthSync() > 0;
    } catch (_) {
      return false;
    }
  }

  AudioPlayer _ensurePlayer() {
    if (_player == null) {
      final p = AudioPlayer();
      _player = p;
      _posSub = p.onPositionChanged.listen((d) {
        if (mounted) setState(() => _position = d);
      });
      _durSub = p.onDurationChanged.listen((d) {
        if (mounted) setState(() => _duration = d);
      });
      _stateSub = p.onPlayerStateChanged.listen((s) {
        if (!mounted) return;
        setState(() {
          _playing = s == PlayerState.playing;
          if (s == PlayerState.completed) _position = Duration.zero;
        });
      });
    }
    return _player!;
  }

  void _snack(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
  }

  Future<void> _toggle() async {
    if (widget.debugDisablePlayback) return;
    if (!_filePresent) {
      _snack('The audio file for this note is missing from the phone.');
      return;
    }
    try {
      final p = _ensurePlayer();
      if (_playing) {
        await p.pause();
      } else if (p.state == PlayerState.paused) {
        await p.resume();
      } else {
        await p.play(DeviceFileSource(widget.audioPath));
      }
    } catch (_) {
      _snack('Could not play this recording on this phone.');
    }
  }

  @override
  void dispose() {
    _posSub?.cancel();
    _durSub?.cancel();
    _stateSub?.cancel();
    _player?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!_filePresent) {
      return const Row(
        children: [
          Icon(Icons.music_off, size: 20),
          SizedBox(width: 8),
          Expanded(
            child: Text('The original recording is missing from this phone.'),
          ),
        ],
      );
    }
    final total = _duration ?? widget.expectedDuration ?? Duration.zero;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            FilledButton.tonalIcon(
              icon: Icon(_playing ? Icons.pause : Icons.play_arrow),
              label: Text(_playing ? 'Pause' : 'Play'),
              onPressed: _toggle,
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Text(
                '${formatDuration(_position.inSeconds)} / ${formatDuration(total.inSeconds)}',
              ),
            ),
          ],
        ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          children: [
            if (widget.onShare != null)
              TextButton.icon(
                icon: const Icon(Icons.ios_share),
                label: const Text('Share'),
                onPressed: widget.onShare,
              ),
            if (widget.onSaveCopy != null)
              TextButton.icon(
                icon: const Icon(Icons.download),
                label: const Text('Save audio'),
                onPressed: widget.onSaveCopy,
              ),
          ],
        ),
      ],
    );
  }
}
