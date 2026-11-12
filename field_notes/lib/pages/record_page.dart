import 'package:clock/clock.dart';
import 'package:flutter/material.dart';
import 'package:intl/intl.dart';

import '../main.dart' show formatDuration;

/// The Record tab: the field recorder itself. Recording must work with the
/// phone locked (foreground service), so this page stays simple enough to
/// use one-handed in the field.
class RecordPage extends StatelessWidget {
  const RecordPage({
    super.key,
    required this.recording,
    required this.elapsedSec,
    required this.pocketMode,
    required this.onRecordTap,
  });

  final bool recording;
  final int elapsedSec;
  final bool pocketMode;
  final VoidCallback onRecordTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(title: const Text('Field Notes')),
      body: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 24),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const SizedBox(height: 12),
            Card(
              color: scheme.primaryContainer,
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Row(
                  children: [
                    CircleAvatar(
                      backgroundColor: scheme.primary,
                      child: const Icon(Icons.grass, color: Colors.white),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            // clock.now(): zone-overridable so golden tests
                            // pin the rendered date.
                            DateFormat('EEEE, d MMMM').format(clock.now()),
                            style: const TextStyle(
                              fontSize: 16,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            recording
                                ? 'Recording in progress'
                                : 'Ready for the next field visit',
                            style: TextStyle(
                              fontSize: 13,
                              color: scheme.onPrimaryContainer,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
            const Spacer(),
            Center(
              child: GestureDetector(
                onTap: onRecordTap,
                child: CircleAvatar(
                  radius: 72,
                  backgroundColor: recording ? Colors.red : scheme.primary,
                  child: Icon(
                    recording ? Icons.stop : Icons.mic,
                    size: 64,
                    color: Colors.white,
                  ),
                ),
              ),
            ),
            const SizedBox(height: 16),
            Center(
              child: Text(
                recording
                    ? formatDuration(elapsedSec)
                    : 'Tap to record a field visit',
                style: const TextStyle(
                  fontSize: 18,
                  fontWeight: FontWeight.w500,
                ),
              ),
            ),
            const SizedBox(height: 8),
            if (recording && pocketMode)
              const Center(
                child: Text(
                  'Keeps recording with the screen locked',
                  style: TextStyle(fontSize: 13),
                ),
              ),
            if (recording && !pocketMode)
              const Center(
                child: Text(
                  'Keep the screen on - pocket recording is off for this one',
                  style: TextStyle(fontSize: 13, color: Colors.red),
                ),
              ),
            if (recording)
              const Padding(
                padding: EdgeInsets.only(top: 8),
                child: Center(
                  child: Text(
                    'Tap the red button to stop and review the note',
                    style: TextStyle(fontSize: 13),
                  ),
                ),
              ),
            const Spacer(flex: 2),
          ],
        ),
      ),
    );
  }
}
