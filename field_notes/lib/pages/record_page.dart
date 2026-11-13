import 'package:clock/clock.dart';
import 'package:flutter/material.dart';
import 'package:intl/intl.dart';

import '../main.dart' show formatDuration;
import '../recording_guard.dart';

/// The field recorder. Recording must work with the phone locked
/// (foreground service), so this page stays simple enough to use
/// one-handed in the field. Dark surface: readable in sunlight and calm
/// in the field.
class RecordPage extends StatelessWidget {
  const RecordPage({
    super.key,
    required this.recording,
    this.phase = RecordPhase.idle,
    required this.elapsedSec,
    required this.pocketMode,
    required this.onRecordTap,
    this.onBack,
  });

  final bool recording;

  /// Serialized recorder lifecycle state; drives the transitional
  /// "Starting"/"Stopping" feedback so one press visibly owns the button.
  final RecordPhase phase;
  final int elapsedSec;
  final bool pocketMode;
  final VoidCallback onRecordTap;

  /// Optional: return to the notes home (used when Record is presented
  /// from the home screen's record button).
  final VoidCallback? onBack;

  static const _bg = Color(0xFF12291A);
  static const _text = Color(0xFFF6F3EC);
  static const _muted = Color(0xFF8FA895);
  static const _stopRed = Color(0xFFE53935);

  @override
  Widget build(BuildContext context) {
    final busy =
        phase == RecordPhase.starting || phase == RecordPhase.stopping;
    return Scaffold(
      backgroundColor: _bg,
      body: SafeArea(
        child: LayoutBuilder(
          builder: (context, constraints) {
            // Short screens (or the 800x600 test window) get a tighter
            // timer and spacings so nothing overflows.
            final compact = constraints.maxHeight < 620;
            return SingleChildScrollView(
              child: ConstrainedBox(
                constraints: BoxConstraints(
                  minHeight: constraints.maxHeight,
                ),
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Column(
                      children: [
                        Padding(
                          padding: const EdgeInsets.fromLTRB(16, 14, 16, 0),
                          child: Row(
                            children: [
                              if (onBack != null)
                                _RoundIconButton(
                                  icon: Icons.chevron_left,
                                  tooltip: 'Back to notes',
                                  onTap: onBack!,
                                )
                              else
                                const SizedBox(width: 44),
                              const SizedBox(width: 12),
                              const Text(
                                'Field visit',
                                style: TextStyle(
                                  fontSize: 20,
                                  fontWeight: FontWeight.w700,
                                  color: _text,
                                ),
                              ),
                              const Spacer(),
                              if (recording)
                                Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 14,
                                    vertical: 6,
                                  ),
                                  decoration: BoxDecoration(
                                    color: const Color(0x2ED64545),
                                    border: Border.all(
                                      color: const Color(0x80D64545),
                                      width: 1.2,
                                    ),
                                    borderRadius: BorderRadius.circular(999),
                                  ),
                                  child: const Row(
                                    children: [
                                      CircleAvatar(
                                        radius: 4,
                                        backgroundColor: Color(0xFFFF5252),
                                      ),
                                      SizedBox(width: 6),
                                      Text(
                                        'REC',
                                        style: TextStyle(
                                          fontSize: 13,
                                          fontWeight: FontWeight.w700,
                                          color: Color(0xFFFF8A80),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                            ],
                          ),
                        ),
                        SizedBox(height: compact ? 16 : 40),
                        Text(
                          recording || busy ? 'Recording' : 'Ready',
                          style: const TextStyle(
                            fontSize: 14,
                            letterSpacing: 2,
                            fontWeight: FontWeight.w600,
                            color: _muted,
                          ),
                        ),
                        const SizedBox(height: 8),
                        Text(
                          // clock.now(): zone-overridable so golden tests pin the date.
                          DateFormat('EEEE, d MMMM').format(clock.now()),
                          style: const TextStyle(
                            fontSize: 24,
                            fontWeight: FontWeight.w700,
                            color: _text,
                          ),
                        ),
                        SizedBox(height: compact ? 8 : 18),
                        Text(
                          formatDuration(elapsedSec),
                          style: TextStyle(
                            fontSize: compact ? 60 : 84,
                            fontWeight: FontWeight.w200,
                            letterSpacing: 2,
                            color: _text,
                            fontFeatures: const [
                              FontFeature.tabularFigures(),
                            ],
                          ),
                        ),
                        Text(
                          phase == RecordPhase.starting
                              ? 'Starting the recorder...'
                              : phase == RecordPhase.stopping
                                  ? 'Stopping and saving...'
                                  : recording
                                      ? 'Tap Stop & review when the visit ends'
                                      : 'Tap the mic to record a field visit',
                          style: const TextStyle(fontSize: 15, color: _muted),
                        ),
                      ],
                    ),
                    Column(
                      children: [
                        Center(
                          child: _MainRecordButton(
                            recording: recording,
                            phase: phase,
                            onTap: onRecordTap,
                          ),
                        ),
                        if (recording) ...[
                          const SizedBox(height: 10),
                          Text(
                            pocketMode
                                ? 'Keeps recording with the screen locked'
                                : 'Keep the screen on - pocket recording is off for this one',
                            textAlign: TextAlign.center,
                            style: TextStyle(
                              fontSize: 13,
                              color: pocketMode
                                  ? _muted
                                  : const Color(0xFFFF8A80),
                            ),
                          ),
                        ],
                        const SizedBox(height: 28),
                      ],
                    ),
                  ],
                ),
              ),
            );
          },
        ),
      ),
    );
  }
}

class _RoundIconButton extends StatelessWidget {
  const _RoundIconButton({
    required this.icon,
    required this.tooltip,
    required this.onTap,
  });

  final IconData icon;
  final String tooltip;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: tooltip,
      child: InkWell(
        borderRadius: BorderRadius.circular(14),
        onTap: onTap,
        child: Container(
          width: 44,
          height: 44,
          decoration: BoxDecoration(
            color: const Color(0x14FFFFFF),
            borderRadius: BorderRadius.circular(14),
          ),
          child: Icon(icon, color: RecordPage._text, size: 26),
        ),
      ),
    );
  }
}

/// Decorative level bars, matching the approved mockup. Static by design:
/// they are not a live meter and make no claim about the audio.
/// A proposed control: visible so the layout is reviewable, disabled and
/// clearly marked as not yet in the app.
/// The one big button. Transitional phases add a progress indicator and a
/// dimmed, clearly busy state so a press is acknowledged instantly.
class _MainRecordButton extends StatelessWidget {
  const _MainRecordButton({
    required this.recording,
    required this.phase,
    required this.onTap,
  });

  final bool recording;
  final RecordPhase phase;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final busy =
        phase == RecordPhase.starting || phase == RecordPhase.stopping;
    final isStop = recording || phase == RecordPhase.stopping;
    return Column(
      children: [
        GestureDetector(
          onTap: onTap,
          child: Opacity(
            opacity: busy ? 0.72 : 1,
            child: Container(
              width: 112,
              height: 112,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: isStop ? RecordPage._stopRed : const Color(0xFF1B5E20),
                boxShadow: [
                  BoxShadow(
                    color: (isStop
                            ? RecordPage._stopRed
                            : const Color(0xFF1B5E20))
                        .withValues(alpha: 0.45),
                    blurRadius: 28,
                    offset: const Offset(0, 8),
                  ),
                ],
              ),
              child: Center(
                child: busy
                    ? const SizedBox(
                        width: 44,
                        height: 44,
                        child: CircularProgressIndicator(
                          strokeWidth: 5,
                          color: Colors.white,
                        ),
                      )
                    : isStop
                        ? Container(
                            width: 34,
                            height: 34,
                            decoration: BoxDecoration(
                              color: Colors.white,
                              borderRadius: BorderRadius.circular(8),
                            ),
                          )
                        : const Icon(Icons.mic, size: 52, color: Colors.white),
              ),
            ),
          ),
        ),
        const SizedBox(height: 10),
        Text(
          isStop ? 'Stop & review' : 'Record',
          style: const TextStyle(
            fontSize: 15,
            fontWeight: FontWeight.w700,
            color: RecordPage._text,
          ),
        ),
      ],
    );
  }
}
