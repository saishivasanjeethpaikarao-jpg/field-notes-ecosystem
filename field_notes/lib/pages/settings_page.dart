import 'package:flutter/material.dart';

import '../whisper_models.dart';
import '../fn_theme.dart';
import '../permission_setup.dart';

/// The Settings tab: real, working preferences only - no placeholder
/// sections. Today that is transcription (provider choice + model download).
class SettingsPage extends StatelessWidget {
  const SettingsPage({
    super.key,
    this.profileName = '',
    this.onOpenAccount,
    this.onGoogleSetup,
    this.accountEmail = '',
    this.accountRestoring = false,
    this.googleRestoring = false,
    this.googleStatus = '',
    this.profileLanguages = const [],
    this.onSaveProfile,
    required this.providerId,
    this.speechLanguage = 'auto',
    this.onSetSpeechLanguage,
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
    this.onOpenTranscription,
    this.googleConfigured = false,
    this.googleEmail = '',
    this.onGoogleConnect,
    this.onGoogleDisconnect,
  });

  /// Local profile (this phone only): shown on the notes home greeting.
  final String profileName;
  final VoidCallback? onOpenAccount;
  final VoidCallback? onGoogleSetup;
  final String accountEmail;
  final bool accountRestoring, googleRestoring;
  final String googleStatus;
  final List<String> profileLanguages;

  /// Persists name + languages. Null hides the profile card (tests that do
  /// not exercise the profile keep working unchanged).
  final Future<void> Function(String name, List<String> languages)?
  onSaveProfile;

  final String providerId;
  final String speechLanguage;
  final Future<void> Function(String)? onSetSpeechLanguage;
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

  /// Google Calendar (dedicated app-created calendar only). Hidden unless
  /// the build carries OAuth configuration: no half-working button.
  /// [googleEmail] is the connected account, empty when not connected.
  /// When set, transcription lives on its own detail page.
  final VoidCallback? onOpenTranscription;
  final bool googleConfigured;
  final String googleEmail;
  final Future<void> Function()? onGoogleConnect;
  final Future<void> Function()? onGoogleDisconnect;

  String _providerSummary() {
    if (providerId == 'none') return 'Off - notes stay as recordings';
    if (providerId == 'dragonfly')
      return 'Dragonfly selected - uploads not enabled';
    if (providerId == 'gemini')
      return cloudConfigured
          ? 'Gemini - non-sensitive speech only'
          : 'Gemini selected, not connected';
    if (providerId == 'cloud') {
      return cloudConfigured
          ? 'Cloud, private service'
          : 'Cloud selected, not connected';
    }
    for (final m in whisperModelCatalog) {
      if (m.id == providerId) return 'On-device ${m.displayName}';
    }
    return 'Off - notes stay as recordings';
  }

  List<Widget> _inlineTranscription(BuildContext context) => [
    const _GroupLabel('Transcription'),
    _SettingsGroup(
      children: [
        const Padding(
          padding: EdgeInsets.fromLTRB(16, 14, 16, 8),
          child: Text(
            'On-device transcription: recordings never leave this phone. Cloud transcription, once connected, sends the recording to your private transcription service, which may pass it to an external AI speech provider, and returns only text.',
            style: FnText.caption,
          ),
        ),
        RadioListTile<String>(
          value: 'none',
          groupValue: providerId,
          activeColor: FnColors.primary,
          title: const Text(
            'No transcription (audio only)',
            style: FnText.body,
          ),
          subtitle: const Text('Notes stay as recordings you play back.'),
          onChanged: downloadingModelId != null
              ? null
              : (v) => onSetProvider(v!),
        ),
        RadioListTile<String>(
          value: 'cloud',
          groupValue: providerId,
          activeColor: FnColors.primary,
          title: const Text(
            'Cloud transcription (private service)',
            style: FnText.body,
          ),
          subtitle: Text(
            cloudConfigured
                ? 'Connected. Audio goes to your private transcription service, which may pass it to an external AI speech provider; only text comes back.'
                : 'Not available yet - the private service has not been linked to this app. Use an on-device model meanwhile.',
          ),
          // Not connected = genuinely unavailable, not a dead action
          // that pretends picking it will work.
          onChanged: cloudConfigured && downloadingModelId == null
              ? (v) => onSetProvider(v!)
              : null,
        ),
        if (!cloudConfigured && onConnectDevice != null) ...[
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 0),
            child: FilledButton.icon(
              style: FilledButton.styleFrom(
                backgroundColor: FnColors.primary,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(14),
                ),
              ),
              onPressed: connectionBusy ? null : onConnectDevice,
              icon: const Icon(Icons.cloud_outlined),
              label: const Text('Connect cloud transcription'),
            ),
          ),
          if (connectionState.isNotEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
              child: Text(connectionState, style: FnText.caption),
            ),
          if (onCheckConnection != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
              child: OutlinedButton(
                style: OutlinedButton.styleFrom(
                  foregroundColor: FnColors.primary,
                  side: const BorderSide(color: FnColors.sand),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(14),
                  ),
                ),
                onPressed: connectionBusy ? null : onCheckConnection,
                child: Text(
                  connectionBusy ? 'Checking...' : 'Check connection',
                ),
              ),
            )
          else
            const SizedBox(height: 8),
        ],
        if (!cloudConfigured && onLinkCloud != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
            child: FilledButton.tonalIcon(
              style: FilledButton.styleFrom(
                backgroundColor: FnColors.badgeBg,
                foregroundColor: FnColors.primary,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(14),
                ),
              ),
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
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
            child: TextButton.icon(
              onPressed: onUnlinkCloud,
              icon: const Icon(Icons.link_off, color: Color(0xFFB0402F)),
              label: const Text(
                'Unlink this phone',
                style: TextStyle(color: Color(0xFFB0402F)),
              ),
            ),
          ),
      ],
    ),
    const _GroupLabel('On-device models'),
    _SettingsGroup(
      children: [
        for (final m in whisperModelCatalog) ...[
          RadioListTile<String>(
            value: m.id,
            groupValue: providerId,
            activeColor: FnColors.primary,
            title: Text('On-device ${m.displayName}', style: FnText.body),
            subtitle: Text(
              '${m.qualityNote} Supports Telugu, Hindi and English; accuracy on real field recordings is not yet verified.',
            ),
            onChanged: downloadingModelId != null
                ? null
                : (v) => onSetProvider(v!),
          ),
          if (providerId == m.id && !(modelInstalled[m.id] ?? false))
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
              child: downloadingModelId == m.id
                  ? Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        LinearProgressIndicator(
                          value: downloadProgress,
                          color: FnColors.primary,
                          backgroundColor: FnColors.chipBg,
                        ),
                        const SizedBox(height: 4),
                        Text(
                          'Downloading ${((downloadProgress ?? 0) * 100).toStringAsFixed(0)}% of ${m.displayName.split('(').last.replaceAll(')', '')} - use Wi-Fi',
                          style: FnText.caption,
                        ),
                      ],
                    )
                  : FilledButton.tonalIcon(
                      style: FilledButton.styleFrom(
                        backgroundColor: FnColors.badgeBg,
                        foregroundColor: FnColors.primary,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(14),
                        ),
                      ),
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
              leading: Icon(Icons.check_circle, color: FnColors.primaryLight),
              title: Text('Model downloaded and ready', style: FnText.body),
              dense: true,
            ),
        ],
      ],
    ),
  ];

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: FnColors.background,
      appBar: AppBar(
        backgroundColor: FnColors.background,
        surfaceTintColor: Colors.transparent,
        automaticallyImplyLeading: false,
        title: const Text('Profile & Settings', style: FnText.title),
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(20, 4, 20, 32),
        children: [
          _GroupLabel('Phone'),
          _SettingsGroup(
            children: [
              ListTile(
                leading: const Icon(
                  Icons.security_outlined,
                  color: FnColors.primary,
                ),
                title: const Text('Phone permissions'),
                subtitle: const Text(
                  'Microphone, location and recording notifications',
                ),
                trailing: const Icon(Icons.chevron_right),
                onTap: () => Navigator.of(context).push<void>(
                  MaterialPageRoute(builder: (_) => const PermissionSetupPage()),
                ),
              ),
            ],
          ),
          const SizedBox(height: 16),
          if (onGoogleSetup != null) ...[
            _GroupLabel('Connection setup'),
            ListTile(
              leading: const Icon(Icons.login),
              title: const Text('Google, cloud and Calendar'),
              subtitle: const Text(
                'Review sign-in and connect services together',
              ),
              onTap: onGoogleSetup,
            ),
            const SizedBox(height: 16),
          ],
          if (onOpenAccount != null) ...[
            _GroupLabel('App account'),
            _SettingsGroup(
              children: [
                ListTile(
                  leading: const Icon(Icons.account_circle_outlined),
                  title: Text(
                    accountRestoring
                        ? 'Restoring sign-in...'
                        : accountEmail.isEmpty
                        ? 'Sign in to Field Notes'
                        : accountEmail,
                  ),
                  subtitle: const Text(
                    'Email + app password or Google. Notes stay on this phone.',
                  ),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: onOpenAccount,
                ),
              ],
            ),
            const SizedBox(height: 12),
          ],
          if (onSaveProfile != null) ...[
            _SettingsGroup(
              children: [
                ListTile(
                  leading: CircleAvatar(
                    backgroundColor: FnColors.badgeBg,
                    child: Text(
                      profileName.trim().isEmpty
                          ? '?'
                          : profileName.trim()[0].toUpperCase(),
                      style: const TextStyle(
                        fontWeight: FontWeight.w700,
                        color: FnColors.primary,
                      ),
                    ),
                  ),
                  title: Text(
                    profileName.trim().isEmpty
                        ? 'Your profile'
                        : profileName.trim(),
                    style: FnText.body,
                  ),
                  subtitle: Text(
                    profileName.trim().isEmpty
                        ? 'Add a name and preferred languages'
                        : profileLanguages.isEmpty
                        ? 'No preferred languages set'
                        : 'Prefers ${profileLanguages.join(', ')}',
                  ),
                  trailing: TextButton(
                    onPressed: () => showDialog<void>(
                      context: context,
                      builder: (_) => _ProfileDialog(
                        initialName: profileName,
                        initialLanguages: profileLanguages,
                        onSave: onSaveProfile!,
                      ),
                    ),
                    child: Text(
                      profileName.trim().isEmpty ? 'Set up' : 'Edit',
                      style: const TextStyle(
                        fontWeight: FontWeight.w700,
                        color: FnColors.primary,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ],
          if (googleConfigured) ...[
            const _GroupLabel('Calendar'),
            _SettingsGroup(
              children: [
                const Padding(
                  padding: EdgeInsets.fromLTRB(16, 14, 16, 8),
                  child: Text(
                    'Connects to a dedicated Field Notes calendar in your Google account. The app can only see that one calendar - never your other calendars.',
                    style: FnText.caption,
                  ),
                ),
                ListTile(
                  leading: const Icon(
                    Icons.event_outlined,
                    color: FnColors.primary,
                  ),
                  title: const Text('Google Calendar', style: FnText.body),
                  subtitle: Text(
                    googleRestoring
                        ? 'Restoring connection...'
                        : googleEmail.isEmpty
                        ? (googleStatus.isEmpty
                              ? 'Not connected'
                              : googleStatus)
                        : 'Connected as $googleEmail',
                  ),
                  trailing: TextButton(
                    onPressed: googleRestoring
                        ? null
                        : googleEmail.isEmpty
                        ? (onGoogleConnect == null
                              ? null
                              : () => onGoogleConnect!())
                        : onGoogleDisconnect,
                    child: Text(
                      googleEmail.isEmpty ? 'Connect' : 'Disconnect',
                      style: const TextStyle(
                        fontWeight: FontWeight.w700,
                        color: FnColors.primary,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ],
          if (onOpenTranscription != null) ...[
            const _GroupLabel('Transcription'),
            _SettingsGroup(
              children: [
                ListTile(
                  leading: const Icon(
                    Icons.graphic_eq,
                    color: FnColors.primary,
                  ),
                  title: const Text('Transcription', style: FnText.body),
                  subtitle: Text(_providerSummary()),
                  trailing: const Icon(
                    Icons.chevron_right,
                    color: FnColors.muted,
                  ),
                  onTap: onOpenTranscription,
                ),
              ],
            ),
          ] else
            ..._inlineTranscription(context),
          const _GroupLabel('About'),
          _SettingsGroup(
            children: const [
              ListTile(
                title: Text('Field Notes', style: FnText.body),
                subtitle: Text('Made for family.'),
              ),
              Padding(
                padding: EdgeInsets.fromLTRB(16, 0, 16, 14),
                child: Text(
                  'Notes are stored on this phone. Audio uploads only after you tap Transcribe now for a note; unfinished requests may retry. Sharing and Calendar send only what you choose.',
                  style: FnText.caption,
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _GroupLabel extends StatelessWidget {
  const _GroupLabel(this.text);

  final String text;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 18, 4, 8),
      child: Text(
        text.toUpperCase(),
        style: const TextStyle(
          fontSize: 12,
          letterSpacing: 1.2,
          fontWeight: FontWeight.w700,
          color: FnColors.faint,
        ),
      ),
    );
  }
}

class _SettingsGroup extends StatelessWidget {
  const _SettingsGroup({required this.children});

  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    // Material (not a decorated Container) so ListTiles inside paint their
    // ink splashes correctly.
    return Material(
      color: FnColors.card,
      borderRadius: BorderRadius.circular(20),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: children,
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

/// Local profile editor: name + preferred languages, stored on this phone
/// only. Used by the notes home greeting and future language hints.
class _ProfileDialog extends StatefulWidget {
  const _ProfileDialog({
    required this.initialName,
    required this.initialLanguages,
    required this.onSave,
  });

  final String initialName;
  final List<String> initialLanguages;
  final Future<void> Function(String name, List<String> languages) onSave;

  @override
  State<_ProfileDialog> createState() => _ProfileDialogState();
}

class _ProfileDialogState extends State<_ProfileDialog> {
  late final TextEditingController _name = TextEditingController(
    text: widget.initialName,
  );
  late final Set<String> _languages = {...widget.initialLanguages};
  bool _busy = false;

  static const _known = ['Telugu', 'Hindi', 'English'];

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    if (_busy) return;
    setState(() => _busy = true);
    await widget.onSave(_name.text, _known.where(_languages.contains).toList());
    if (mounted) Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Your profile'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          TextField(
            controller: _name,
            enabled: !_busy,
            maxLength: 40,
            textCapitalization: TextCapitalization.words,
            decoration: const InputDecoration(
              labelText: 'Name',
              hintText: 'What should the app call you?',
            ),
          ),
          const SizedBox(height: 4),
          const Text('Languages you speak', style: FnText.caption),
          for (final l in _known)
            CheckboxListTile(
              dense: true,
              contentPadding: EdgeInsets.zero,
              controlAffinity: ListTileControlAffinity.leading,
              activeColor: FnColors.primary,
              title: Text(l),
              value: _languages.contains(l),
              onChanged: _busy
                  ? null
                  : (v) => setState(
                      () =>
                          v == true ? _languages.add(l) : _languages.remove(l),
                    ),
            ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: _busy ? null : () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        FilledButton(
          style: FilledButton.styleFrom(backgroundColor: FnColors.primary),
          onPressed: _busy ? null : _save,
          child: _busy
              ? const SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Text('Save'),
        ),
      ],
    );
  }
}

/// Detail page: everything about how recordings become text. Reached from a
/// single row on the main Settings page so the main page stays short.
class TranscriptionSettingsPage extends StatelessWidget {
  const TranscriptionSettingsPage({
    super.key,
    required this.providerId,
    this.speechLanguage = 'auto',
    this.onSetSpeechLanguage,
    this.cloudConfigured = false,
    this.dragonflyEnabled = false,
    this.dragonflyConsent = false,
    this.onRevokeDragonfly,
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
  final String speechLanguage;
  final Future<void> Function(String)? onSetSpeechLanguage;
  final bool cloudConfigured;
  final bool dragonflyEnabled;
  final bool dragonflyConsent;
  final Future<bool> Function()? onRevokeDragonfly;
  final Map<String, bool> modelInstalled;
  final String? downloadingModelId;
  final double? downloadProgress;
  final void Function(String providerId) onSetProvider;
  final void Function(WhisperModel model) onDownloadModel;
  final Future<String?> Function(String code)? onLinkCloud;
  final void Function()? onUnlinkCloud;
  final VoidCallback? onConnectDevice;
  final VoidCallback? onCheckConnection;
  final String connectionState;
  final bool connectionBusy;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: FnColors.background,
      appBar: AppBar(
        backgroundColor: FnColors.background,
        surfaceTintColor: Colors.transparent,
        title: const Text('Transcription', style: FnText.title),
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(20, 4, 20, 32),
        children: [
          const _GroupLabel('Transcription'),
          _SettingsGroup(
            children: [
              const Padding(
                padding: EdgeInsets.fromLTRB(16, 14, 16, 8),
                child: Text(
                  'On-device transcription: recordings never leave this phone. Cloud transcription, once connected, sends the recording to your private transcription service, which may pass it to an external AI speech provider, and returns only text.',
                  style: FnText.caption,
                ),
              ),
              RadioListTile<String>(
                value: 'none',
                groupValue: providerId,
                activeColor: FnColors.primary,
                title: const Text(
                  'No transcription (audio only)',
                  style: FnText.body,
                ),
                subtitle: const Text('Notes stay as recordings you play back.'),
                onChanged: downloadingModelId != null
                    ? null
                    : (v) => onSetProvider(v!),
              ),
              RadioListTile<String>(
                value: 'cloud',
                groupValue: providerId,
                activeColor: FnColors.primary,
                title: const Text(
                  'Cloud transcription (private service)',
                  style: FnText.body,
                ),
                subtitle: Text(
                  cloudConfigured
                      ? 'Connected. Audio goes to your private transcription service, which may pass it to an external AI speech provider; only text comes back.'
                      : 'Not available yet - the private service has not been linked to this app. Use an on-device model meanwhile.',
                ),
                // Not connected = genuinely unavailable, not a dead action
                // that pretends picking it will work.
                onChanged: cloudConfigured && downloadingModelId == null
                    ? (v) => onSetProvider(v!)
                    : null,
              ),
              RadioListTile<String>(
                value: 'gemini',
                groupValue: providerId,
                activeColor: FnColors.primary,
                title: const Text(
                  'Gemini - non-sensitive professional speech',
                  style: FnText.body,
                ),
                subtitle: const Text(
                  'Optional Google free-tier processing with human review and product improvement. Long recordings use resumable sections; shared free limits can pause work. Separate consent required. No summaries or silent fallback.',
                ),
                onChanged: cloudConfigured && downloadingModelId == null
                    ? (v) => onSetProvider(v!)
                    : null,
              ),
              if (!cloudConfigured && onConnectDevice != null) ...[
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 0),
                  child: FilledButton.icon(
                    style: FilledButton.styleFrom(
                      backgroundColor: FnColors.primary,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(14),
                      ),
                    ),
                    onPressed: connectionBusy ? null : onConnectDevice,
                    icon: const Icon(Icons.cloud_outlined),
                    label: const Text('Connect cloud transcription'),
                  ),
                ),
                if (connectionState.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
                    child: Text(connectionState, style: FnText.caption),
                  ),
                if (onCheckConnection != null)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
                    child: OutlinedButton(
                      style: OutlinedButton.styleFrom(
                        foregroundColor: FnColors.primary,
                        side: const BorderSide(color: FnColors.sand),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(14),
                        ),
                      ),
                      onPressed: connectionBusy ? null : onCheckConnection,
                      child: Text(
                        connectionBusy ? 'Checking...' : 'Check connection',
                      ),
                    ),
                  )
                else
                  const SizedBox(height: 8),
              ],
              if (!cloudConfigured && onLinkCloud != null)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                  child: FilledButton.tonalIcon(
                    style: FilledButton.styleFrom(
                      backgroundColor: FnColors.badgeBg,
                      foregroundColor: FnColors.primary,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(14),
                      ),
                    ),
                    onPressed: () => showDialog<void>(
                      context: context,
                      builder: (_) => _LinkServiceDialog(onLink: onLinkCloud!),
                    ),
                    icon: const Icon(Icons.link),
                    label: const Text(
                      'Link private service with a family code',
                    ),
                  ),
                ),
              if (cloudConfigured && onUnlinkCloud != null)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                  child: TextButton.icon(
                    onPressed: onUnlinkCloud,
                    icon: const Icon(Icons.link_off, color: Color(0xFFB0402F)),
                    label: const Text(
                      'Unlink this phone',
                      style: TextStyle(color: Color(0xFFB0402F)),
                    ),
                  ),
                ),
              RadioListTile<String>(
                value: 'dragonfly',
                groupValue: providerId,
                activeColor: FnColors.primary,
                title: const Text(
                  'Dragonfly - private test',
                  style: FnText.body,
                ),
                subtitle: Text(
                  dragonflyEnabled
                      ? 'Additional experimental option. Whole recordings up to 90 seconds. Separate consent and Transcribe now required. Auto, Telugu, Hindi and English settings; only synthetic English checked. Shared free quota; no paid fallback. Private access is not zero retention.'
                      : 'Additional option, not a replacement. Connection passed a synthetic English test. Recording uploads are not enabled. Shared free quota; Telugu and natural long recordings unverified.',
                ),
                onChanged:
                    !dragonflyEnabled ||
                        !cloudConfigured ||
                        downloadingModelId != null
                    ? null
                    : (v) => onSetProvider(v!),
              ),
              if (dragonflyConsent && onRevokeDragonfly != null)
                TextButton.icon(
                  onPressed: () => onRevokeDragonfly!(),
                  icon: const Icon(Icons.link_off),
                  label: const Text('Remove Dragonfly consent'),
                ),
            ],
          ),
          const _GroupLabel('On-device models'),
          _SettingsGroup(
            children: [
              for (final m in whisperModelCatalog) ...[
                RadioListTile<String>(
                  value: m.id,
                  groupValue: providerId,
                  activeColor: FnColors.primary,
                  title: Text('On-device ${m.displayName}', style: FnText.body),
                  subtitle: Text(
                    '${m.qualityNote} Supports Telugu, Hindi and English; accuracy on real field recordings is not yet verified.',
                  ),
                  onChanged: downloadingModelId != null
                      ? null
                      : (v) => onSetProvider(v!),
                ),
                if (providerId == m.id && !(modelInstalled[m.id] ?? false))
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                    child: downloadingModelId == m.id
                        ? Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              LinearProgressIndicator(
                                value: downloadProgress,
                                color: FnColors.primary,
                                backgroundColor: FnColors.chipBg,
                              ),
                              const SizedBox(height: 4),
                              Text(
                                'Downloading ${((downloadProgress ?? 0) * 100).toStringAsFixed(0)}% of ${m.displayName.split('(').last.replaceAll(')', '')} - use Wi-Fi',
                                style: FnText.caption,
                              ),
                            ],
                          )
                        : FilledButton.tonalIcon(
                            style: FilledButton.styleFrom(
                              backgroundColor: FnColors.badgeBg,
                              foregroundColor: FnColors.primary,
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(14),
                              ),
                            ),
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
                    leading: Icon(
                      Icons.check_circle,
                      color: FnColors.primaryLight,
                    ),
                    title: Text(
                      'Model downloaded and ready',
                      style: FnText.body,
                    ),
                    dense: true,
                  ),
              ],
            ],
          ),
          if (onSetSpeechLanguage != null) ...[
            const _GroupLabel('Speech language'),
            _SettingsGroup(
              children: [
                const Padding(
                  padding: EdgeInsets.all(16),
                  child: Text(
                    'Auto is the default for Telugu, Hindi, English and mixed speech. Detection can be wrong. Choose a language only as a fallback, then check the words against the audio.',
                    style: FnText.caption,
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
                  child: Wrap(
                    spacing: 8,
                    runSpacing: 4,
                    children: [
                      for (final entry in const {
                        'auto': 'Auto',
                        'te': 'Telugu',
                        'hi': 'Hindi',
                        'en': 'English',
                      }.entries)
                        ChoiceChip(
                          label: Text(entry.value),
                          selected: speechLanguage == entry.key,
                          onSelected: (_) => onSetSpeechLanguage!(entry.key),
                        ),
                    ],
                  ),
                ),
              ],
            ),
            const SizedBox(height: 16),
          ],
        ],
      ),
    );
  }
}
