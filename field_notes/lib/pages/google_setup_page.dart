import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../fn_theme.dart';

const googleSetupKey = 'google-connections-setup-v1';

/// One visible entry point. The callback owns real identity/consent checks.
class GoogleSetupPage extends StatefulWidget {
  const GoogleSetupPage({
    super.key,
    required this.connect,
    required this.initialStatus,
  });
  final Future<String> Function(bool cloud, bool calendar) connect;
  final String initialStatus;
  @override
  State<GoogleSetupPage> createState() => _GoogleSetupPageState();
}

class _GoogleSetupPageState extends State<GoogleSetupPage> {
  bool cloud = true, calendar = true, busy = false;
  String? status;
  Future<void> run() async {
    if (busy) return;
    setState(() => busy = true);
    try {
      final result = await widget.connect(cloud, calendar);
      if (mounted) setState(() => status = result);
    } catch (_) {
      if (mounted)
        setState(
          () => status = 'Setup did not finish. Existing notes and connections are kept. Try again when online.',
        );
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> finish() async {
    final saved = await (await SharedPreferences.getInstance()).setBool(
      googleSetupKey,
      true,
    );
    if (saved && mounted) Navigator.pop(context);
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !busy,
    child: Scaffold(
      backgroundColor: FnColors.background,
      appBar: AppBar(
        title: const Text('Google setup'),
        automaticallyImplyLeading: !busy,
      ),
      body: SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(20),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text('Connect your account', style: FnText.heading),
              const SizedBox(height: 12),
              const Text(
                'Choose your Google account once. Field Notes signs you in and connects the services you select below, with each required permission prompt. Existing connections are kept; setup never silently switches another account.',
                style: FnText.body,
              ),
              const SizedBox(height: 16),
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                value: cloud,
                onChanged: busy ? null : (v) => setState(() => cloud = v!),
                title: const Text('Cloud transcription'),
                subtitle: const Text(
                  'Checks family access. A separate review explains audio sharing. No recording or transcript is uploaded during setup.',
                ),
              ),
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                value: calendar,
                onChanged: busy ? null : (v) => setState(() => calendar = v!),
                title: const Text('Google Calendar'),
                subtitle: const Text(
                  'Asks Google for access only to calendars created by Field Notes. Events still need your review and Save.',
                ),
              ),
              const SizedBox(height: 12),
              Text(status ?? widget.initialStatus, style: FnText.body),
              const SizedBox(height: 20),
              if (busy)
                const LinearProgressIndicator()
              else ...[
                SizedBox(
                  width: double.infinity,
                  child: FilledButton.icon(
                    onPressed: run,
                    icon: const Icon(Icons.login),
                    label: Text(
                      status == null
                          ? 'Continue with Google'
                          : 'Try setup again',
                    ),
                  ),
                ),
                SizedBox(
                  width: double.infinity,
                  child: TextButton(
                    onPressed: finish,
                    child: Text(
                      status == null
                          ? 'Use on this phone for now'
                          : 'Continue to Field Notes',
                    ),
                  ),
                ),
              ],
              const SizedBox(height: 12),
              const Text(
                'Your on-phone notes stay on this phone, including when you sign out. Skipping a service does not disconnect it. You can reopen connection setup from Settings.',
                style: FnText.caption,
              ),
            ],
          ),
        ),
      ),
    ),
  );
}
