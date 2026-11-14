import 'package:flutter/material.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'fn_theme.dart';

/// Records each OS prompt before opening it. A denial is respected, never
/// turned into a prompt loop on every record/location tap.
class AppPermissions {
  static const setupKey = 'permissions-setup-v1';
  static String key(Permission p) => 'permission-asked-v1-${p.value}';
  static Future<PermissionStatus> requestOnce(Permission p) async {
    final status = await p.status;
    if (status.isGranted ||
        status.isLimited ||
        status.isPermanentlyDenied ||
        status.isRestricted)
      return status;
    final prefs = await SharedPreferences.getInstance();
    if (prefs.getBool(key(p)) == true) return status;
    await prefs.setBool(key(p), true);
    return p.request();
  }

  static Future<bool> needsSetup() async =>
      (await SharedPreferences.getInstance()).getBool(setupKey) != true;
  static Future<void> finishSetup() async {
    await (await SharedPreferences.getInstance()).setBool(setupKey, true);
  }
}

class PermissionSetupPage extends StatefulWidget {
  const PermissionSetupPage({super.key});
  @override
  State<PermissionSetupPage> createState() => _PermissionSetupPageState();
}

class _PermissionSetupPageState extends State<PermissionSetupPage> {
  bool busy = false;
  final Map<Permission, String> results = {};
  Future<void> request() async {
    setState(() => busy = true);
    for (final p in [
      Permission.microphone,
      Permission.locationWhenInUse,
      Permission.notification,
    ]) {
      try {
        final status = await AppPermissions.requestOnce(p);
        if (mounted)
          setState(
            () => results[p] = status.isGranted
                ? 'Allowed'
                : 'Not allowed - optional; change in phone settings',
          );
      } catch (_) {
        if (mounted)
          setState(() => results[p] = 'Unavailable - you can continue');
      }
    }
    if (mounted) setState(() => busy = false);
  }

  Future<void> finish() async {
    await AppPermissions.finishSetup();
    if (mounted) Navigator.pop(context);
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    backgroundColor: FnColors.background,
    appBar: AppBar(title: const Text('Set up Field Notes')),
    body: SafeArea(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('Ready for a field visit', style: FnText.heading),
            const SizedBox(height: 12),
            const Text(
              'Choose what this phone can use. Your notes stay available if you skip a permission. Nothing is recorded, located or uploaded by this setup.',
              style: FnText.body,
            ),
            for (final entry in [
              (
                Permission.microphone,
                Icons.mic_none,
                'Microphone',
                'Record your voice notes.',
              ),
              (
                Permission.locationWhenInUse,
                Icons.place_outlined,
                'Location while using the app',
                'Save a place only when you tap Capture location. No background tracking.',
              ),
              (
                Permission.notification,
                Icons.notifications_none,
                'Notifications',
                'Show recording controls and transcript/reminder alerts. Android may hide recording controls if denied.',
              ),
            ])
              Padding(
                padding: const EdgeInsets.only(top: 18),
                child: ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(entry.$2, color: FnColors.primary),
                  title: Text(entry.$3),
                  subtitle: Text(
                    '${entry.$4}${results[entry.$1] == null ? '' : '\n${results[entry.$1]}'}',
                  ),
                ),
              ),
            const SizedBox(height: 20),
            if (busy)
              const LinearProgressIndicator()
            else ...[
              SizedBox(
                width: double.infinity,
                child: FilledButton(
                  onPressed: request,
                  child: const Text('Review phone permissions'),
                ),
              ),
              SizedBox(
                width: double.infinity,
                child: TextButton(
                  onPressed: finish,
                  child: Text(results.isEmpty ? 'Not now' : 'Continue'),
                ),
              ),
              TextButton(
                onPressed: openAppSettings,
                child: const Text('Open phone settings'),
              ),
            ],
            const SizedBox(height: 12),
            const Text(
              'Camera or gallery access is requested only if needed when adding photos. Google login and audio sharing have their own separate consent.',
              style: FnText.caption,
            ),
          ],
        ),
      ),
    ),
  );
}
