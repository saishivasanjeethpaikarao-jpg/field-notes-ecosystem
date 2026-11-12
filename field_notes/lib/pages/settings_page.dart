import 'package:flutter/material.dart';

import '../whisper_models.dart';

/// The Settings tab: real, working preferences only - no placeholder
/// sections. Today that is transcription (provider choice + model download).
class SettingsPage extends StatelessWidget {
  const SettingsPage({
    super.key,
    required this.providerId,
    this.cloudConfigured = false,
    required this.modelInstalled,
    required this.downloadingModelId,
    required this.downloadProgress,
    required this.onSetProvider,
    required this.onDownloadModel,
    this.onLinkCloud,
    this.onUnlinkCloud,
    this.onConnectDevice,
    this.onCheckConnection,
    this.connectionState = '',
    this.connectionBusy = false,
  });

  final String providerId;
  final bool cloudConfigured;
  final Map<String, bool> modelInstalled;
  final String? downloadingModelId;
  final double? downloadProgress;
  final void Function(String providerId) onSetProvider;
  final void Function(WhisperModel model) onDownloadModel;

  /// Linking the private transcription service: called with the one-time
  /// family code; returns null on success or a user-readable error. When
  /// null, the link button is hidden (tests without a service keep the old
  /// look).
  final Future<String?> Function(String code)? onLinkCloud;
  final void Function()? onUnlinkCloud;
  final VoidCallback? onConnectDevice;
  final VoidCallback? onCheckConnection;
  final String connectionState;
  final bool connectionBusy;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Settings')),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(24, 8, 24, 32),
        children: [
          const Text('Field Notes 1.9.0', style: TextStyle(fontSize: 13)),
          const SizedBox(height: 12),
          Text('Transcription', style: Theme.of(context).textTheme.titleLarge),
          const SizedBox(height: 4),
          const Text(
            'On-device transcription: recordings never leave this phone. Cloud transcription, once connected, sends the recording to your private transcription service and returns only text.',
          ),
          RadioListTile<String>(
            value: 'none',
            groupValue: providerId,
            title: const Text('No transcription (audio only)'),
            subtitle: const Text('Notes stay as recordings you play back.'),
            onChanged: downloadingModelId != null
                ? null
                : (v) => onSetProvider(v!),
          ),
          RadioListTile<String>(
            value: 'cloud',
            groupValue: providerId,
            title: const Text('Cloud transcription (private service)'),
            subtitle: Text(
              cloudConfigured
                  ? 'Connected. Audio goes to your private transcription service; only text comes back.'
                  : 'Not available yet - the private service has not been linked to this app. Use an on-device model meanwhile.',
            ),
            // Not connected = genuinely unavailable, not a dead action
            // that pretends picking it will work.
            onChanged: cloudConfigured && downloadingModelId == null
                ? (v) => onSetProvider(v!)
                : null,
          ),
          if (!cloudConfigured && onConnectDevice != null) ...[
            FilledButton.icon(
              onPressed: connectionBusy ? null : onConnectDevice,
              icon: const Icon(Icons.cloud_outlined),
              label: const Text('Connect cloud transcription'),
            ),
            if (connectionState.isNotEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 8),
                child: Text(connectionState),
              ),
            if (onCheckConnection != null)
              OutlinedButton(
                onPressed: connectionBusy ? null : onCheckConnection,
                child: Text(
                  connectionBusy ? 'Checking...' : 'Check connection',
                ),
              ),
          ],
          if (!cloudConfigured && onLinkCloud != null)
            Padding(
              padding: const EdgeInsets.only(left: 16, top: 4),
              child: FilledButton.tonalIcon(
                onPressed: () => showDialog<void>(
                  context: context,
                  builder: (_) => _LinkServiceDialog(onLink: onLinkCloud!),
                ),
                icon: const Icon(Icons.link),
                label: const Text('Link private service with a family code'),
              ),
            ),
          if (cloudConfigured && onUnlinkCloud != null)
            Padding(
              padding: const EdgeInsets.only(left: 16, top: 4),
              child: TextButton.icon(
                onPressed: onUnlinkCloud,
                icon: const Icon(Icons.link_off),
                label: const Text('Unlink this phone'),
              ),
            ),
          for (final m in whisperModelCatalog) ...[
            RadioListTile<String>(
              value: m.id,
              groupValue: providerId,
              title: Text('On-device ${m.displayName}'),
              subtitle: Text(
                '${m.qualityNote} Says it can auto-detect Telugu, Hindi and English - not yet verified on real field recordings.',
              ),
              onChanged: downloadingModelId != null
                  ? null
                  : (v) => onSetProvider(v!),
            ),
            if (providerId == m.id && !(modelInstalled[m.id] ?? false))
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: downloadingModelId == m.id
                    ? Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          LinearProgressIndicator(value: downloadProgress),
                          const SizedBox(height: 4),
                          Text(
                            'Downloading ${((downloadProgress ?? 0) * 100).toStringAsFixed(0)}% of ${m.displayName.split('(').last.replaceAll(')', '')} - use Wi-Fi',
                          ),
                        ],
                      )
                    : FilledButton.tonalIcon(
                        onPressed: downloadingModelId != null
                            ? null
                            : () => onDownloadModel(m),
                        icon: const Icon(Icons.download),
                        label: Text(
                          'Download model (${m.displayName.split('(').last.replaceAll(')', '')}, Wi-Fi)',
                        ),
                      ),
              ),
            if (providerId == m.id && (modelInstalled[m.id] ?? false))
              const ListTile(
                leading: Icon(Icons.check_circle, color: Colors.green),
                title: Text('Model downloaded and ready'),
                dense: true,
              ),
          ],
        ],
      ),
    );
  }
}

/// One-time linking: the family code (delivered through the vault copy
/// flow, single-use, 30-minute life) exchanges for this phone's own token.
/// The code is never stored by the app.
class _LinkServiceDialog extends StatefulWidget {
  const _LinkServiceDialog({required this.onLink});

  final Future<String?> Function(String code) onLink;

  @override
  State<_LinkServiceDialog> createState() => _LinkServiceDialogState();
}

class _LinkServiceDialogState extends State<_LinkServiceDialog> {
  final _controller = TextEditingController();
  bool _busy = false;
  String? _error;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    final code = _controller.text.trim();
    if (code.isEmpty || _busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    final error = await widget.onLink(code);
    if (!mounted) return;
    if (error == null) {
      Navigator.of(context).pop();
      return;
    }
    setState(() {
      _busy = false;
      _error = error;
    });
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Link private service'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text(
            'Enter the one-time family code. It works once, for 30 minutes after it was made.',
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _controller,
            enabled: !_busy,
            autocorrect: false,
            textCapitalization: TextCapitalization.characters,
            decoration: const InputDecoration(
              labelText: 'Family code',
              hintText: 'XXXX-XXXX-XXXX',
              border: OutlineInputBorder(),
            ),
            onSubmitted: (_) => _submit(),
          ),
          if (_error != null) ...[
            const SizedBox(height: 8),
            Text(
              _error!,
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
          ],
        ],
      ),
      actions: [
        TextButton(
          onPressed: _busy ? null : () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: _busy ? null : _submit,
          child: _busy
              ? const SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Text('Link'),
        ),
      ],
    );
  }
}
