import 'package:flutter/material.dart';

import '../app_account.dart';
import '../fn_theme.dart';

class AccountPage extends StatefulWidget {
  const AccountPage({
    super.key,
    required this.account,
    required this.beforeLeaving,
  });
  final AppAccount account;

  /// Revoke family credential and disconnect Calendar before account exit.
  final Future<bool> Function() beforeLeaving;
  @override
  State<AccountPage> createState() => _AccountPageState();
}

class _AccountPageState extends State<AccountPage> {
  final email = TextEditingController();
  final password = TextEditingController();
  bool create = false;
  @override
  void initState() {
    super.initState();
    widget.account.addListener(_changed);
    widget.account.run(() async => '');
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    widget.account.removeListener(_changed);
    email.dispose();
    password.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    final a = widget.account;
    if (create) {
      await a.create(email.text, password.text);
    } else {
      await a.signIn(email.text, password.text);
    }
    password.clear();
  }

  Future<void> _exit({bool delete = false}) async {
    final yes = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: Text(delete ? 'Delete app account?' : 'Sign out?'),
        content: Text(
          delete
              ? 'This removes your Firebase app account. Notes on this phone, Calendar events and separate family access records are not deleted. Enter your current Field Notes password below first if you use a password. Google accounts will ask you to sign in again.'
              : 'Notes remain on this phone and are visible to anyone using this app here. Family cloud access and Calendar will disconnect first.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(c, true),
            child: Text(delete ? 'Delete account' : 'Sign out'),
          ),
        ],
      ),
    );
    if (yes != true || !mounted) return;
    if (!await widget.beforeLeaving()) return;
    if (delete) {
      await widget.account.delete(password: password.text);
    } else {
      await widget.account.signOut();
    }
    password.clear();
  }

  @override
  Widget build(BuildContext context) {
    final a = widget.account;
    final logged = a.user != null;
    return Scaffold(
      backgroundColor: FnColors.background,
      appBar: AppBar(title: const Text('Field Notes account')),
      body: ListView(
        padding: const EdgeInsets.all(20),
        children: [
          const Text(
            'On this phone',
            style: TextStyle(fontWeight: FontWeight.bold, fontSize: 20),
          ),
          const SizedBox(height: 8),
          const Text(
            'Signing in does not upload, sync or move recordings between accounts. Anyone using this app on this phone can see its saved notes. Family cloud access and Google Calendar need separate permission.',
          ),
          const SizedBox(height: 12),
          const SizedBox(height: 24),
          if (logged) ...[
            Text(
              a.displayIdentity,
              style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: 8),
            Text(
              a.providers.contains('google.com')
                  ? 'Signed in with Google'
                  : 'Signed in to Field Notes',
            ),
            const Text(
              'Your sign-in stays saved on this phone. No recordings are uploaded by signing in.',
            ),
            const SizedBox(height: 16),
            TextButton(
              onPressed: a.busy ? null : () => _exit(),
              child: const Text('Sign out'),
            ),
            ExpansionTile(
              title: const Text('Account options'),
              tilePadding: EdgeInsets.zero,
              children: [
                if (!a.verified &&
                    !a.providers.contains('google.com') &&
                    a.user?.email != null) ...[
                  TextButton(
                    onPressed: a.busy ? null : a.verifyEmail,
                    child: const Text('Send verification email'),
                  ),
                  TextButton(
                    onPressed: a.busy ? null : a.refresh,
                    child: const Text('I verified my email'),
                  ),
                ],
                if (!a.providers.contains('google.com'))
                  OutlinedButton(
                    onPressed: a.busy ? null : () => a.google(link: true),
                    child: const Text('Link Google sign-in'),
                  ),
                TextField(
                  controller: password,
                  obscureText: true,
                  autocorrect: false,
                  enableSuggestions: false,
                  decoration: InputDecoration(
                    labelText: a.providers.contains('password')
                        ? 'Current Field Notes password (for account deletion)'
                        : 'New Field Notes password (optional)',
                  ),
                ),
                if (!a.providers.contains('password') && a.user?.email != null)
                  OutlinedButton(
                    onPressed: a.busy || !a.verified
                        ? null
                        : () => a
                              .linkPassword(password.text)
                              .then((_) => password.clear()),
                    child: const Text('Add Field Notes password'),
                  ),

                TextButton(
                  onPressed: a.busy ? null : () => _exit(delete: true),
                  child: const Text('Delete app account'),
                ),
              ],
            ),
          ] else if (!a.initialized && a.busy) ...[
            const Center(child: CircularProgressIndicator()),
          ] else ...[
            FilledButton.icon(
              onPressed: a.busy ? null : () => a.google(),
              icon: const Icon(Icons.account_circle_outlined),
              label: const Text('Continue with Google'),
            ),
            const SizedBox(height: 12),
            const Text(
              'Sign in once. Your account stays saved when you close the app.',
            ),
            const SizedBox(height: 20),
            ExpansionTile(
              title: const Text('Use email and app password'),
              tilePadding: EdgeInsets.zero,
              children: [
                TextField(
                  controller: email,
                  keyboardType: TextInputType.emailAddress,
                  autocorrect: false,
                  decoration: const InputDecoration(labelText: 'Email address'),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: password,
                  obscureText: true,
                  autocorrect: false,
                  enableSuggestions: false,
                  decoration: const InputDecoration(
                    labelText: 'Field Notes password',
                    helperText:
                        'Not your Google password. Use at least 12 characters.',
                  ),
                ),
                const SizedBox(height: 20),
                FilledButton(
                  onPressed: a.busy ? null : _submit,
                  child: Text(create ? 'Create app account' : 'Sign in'),
                ),

                TextButton(
                  onPressed: a.busy
                      ? null
                      : () => setState(() => create = !create),
                  child: Text(
                    create
                        ? 'Already have an account? Sign in'
                        : 'Create an account',
                  ),
                ),
                TextButton(
                  onPressed: a.busy ? null : () => a.reset(email.text),
                  child: const Text('Forgot password?'),
                ),
              ],
            ),
          ],
          if (a.busy) const Center(child: CircularProgressIndicator()),
          if (a.message != null && a.message!.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 16),
              child: Text(a.message!, key: const Key('account-message')),
            ),
        ],
      ),
    );
  }
}
