import 'dart:async';

import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:flutter/foundation.dart';

import 'google_calendar.dart';
import 'firebase_config.dart';

const kFirebaseApiKey = String.fromEnvironment(
  'FIELD_NOTES_FIREBASE_API_KEY',
  defaultValue: fieldNotesFirebaseApiKey,
);
const kFirebaseAppId = String.fromEnvironment(
  'FIELD_NOTES_FIREBASE_APP_ID',
  defaultValue: fieldNotesFirebaseAppId,
);
const kFirebaseSenderId = String.fromEnvironment(
  'FIELD_NOTES_FIREBASE_SENDER_ID',
  defaultValue: fieldNotesFirebaseSenderId,
);
const kFirebaseProjectId = String.fromEnvironment(
  'FIELD_NOTES_FIREBASE_PROJECT_ID',
  defaultValue: fieldNotesFirebaseProjectId,
);
const kAppAccountConfigured =
    kFirebaseApiKey != '' &&
    kFirebaseAppId != '' &&
    kFirebaseSenderId != '' &&
    kFirebaseProjectId != '';

/// App identity only. Notes remain on this phone; this class never uploads,
/// reassigns or deletes notes, and never grants family or Calendar access.
class AppAccount extends ChangeNotifier {
  AppAccount({FirebaseAuth? auth})
    : _auth = auth; // Injectable Firebase test adapter.
  FirebaseAuth? _auth;
  Future<void>? _ready;
  StreamSubscription<User?>? _changes;
  bool initialized = false;
  bool _disposed = false;
  void _emit() {
    if (!_disposed) notifyListeners();
  }

  bool get isSignedIn => user != null;
  String get displayIdentity =>
      email ?? user?.displayName ?? 'Signed in to Field Notes';
  bool busy = false;
  String? message;
  User? get user => _auth?.currentUser;
  String? get email {
    final current = user;
    if (current == null) return null;
    if (current.email?.trim().isNotEmpty == true) return current.email;
    for (final provider in current.providerData) {
      if (provider.email?.trim().isNotEmpty == true) return provider.email;
    }
    return null;
  }

  bool get verified => user?.emailVerified ?? false;
  List<String> get providers =>
      user?.providerData.map((p) => p.providerId).toList() ?? [];

  Future<void> initialize() => _ready ??= _initialize().catchError((Object e) {
    _ready = null;
    initialized = true;
    message = errorText(e);
    _emit();
    throw e;
  });
  Future<void> _initialize() async {
    if (_auth == null) {
      if (!kAppAccountConfigured) {
        throw StateError(
          'App account service is not configured in this build.',
        );
      }
      final app = Firebase.apps.isEmpty
          ? await Firebase.initializeApp(
              options: const FirebaseOptions(
                apiKey: kFirebaseApiKey,
                appId: kFirebaseAppId,
                messagingSenderId: kFirebaseSenderId,
                projectId: kFirebaseProjectId,
              ),
            )
          : Firebase.app();
      _auth = FirebaseAuth.instanceFor(app: app);
    }
    if (_disposed) return;
    _changes = _auth!.userChanges().listen(
      (_) {
        _emit();
      },
      onError: (Object e) {
        message = errorText(e);
        _emit();
      },
    );
    initialized = true;
    _emit();
  }

  @override
  void dispose() {
    _disposed = true;
    _changes?.cancel();
    super.dispose();
  }

  static String errorText(Object error) {
    if (error is FirebaseAuthException) {
      return switch (error.code) {
        'invalid-email' => 'Check the email address.',
        'weak-password' => 'Choose a stronger Field Notes password.',
        'requires-recent-login' =>
          'Sign in again before changing this account.',
        'too-many-requests' => 'Too many attempts. Wait before trying again.',
        'network-request-failed' => 'No connection. Try again when online.',
        'credential-already-in-use' ||
        'account-exists-with-different-credential' => 'That credential belongs to another account. Sign in with its existing method first. Accounts were not merged.',
        'provider-already-linked' => 'That sign-in method is already linked.',
        'email-already-in-use' =>
          'Use sign in or password reset for this address.',
        _ =>
          'Sign-in did not complete. Check your details or use password reset.',
      };
    }
    return error is StateError
        ? error.message.toString()
        : 'The account request did not complete. Try again.';
  }

  Future<bool> run(Future<String> Function() action) async {
    if (busy) return false;
    busy = true;
    message = null;
    _emit();
    try {
      await initialize();
      message = await action();
      return true;
    } catch (e) {
      message = errorText(e);
      return false;
    } finally {
      busy = false;
      _emit();
    }
  }

  Future<bool> signIn(String email, String password) => run(() async {
    await _auth!.signInWithEmailAndPassword(
      email: email.trim(),
      password: password,
    );
    return verified
        ? 'Signed in. Notes remain on this phone.'
        : 'Signed in. Verify your email before using account features.';
  });
  Future<bool> create(String email, String password) => run(() async {
    final result = await _auth!.createUserWithEmailAndPassword(
      email: email.trim(),
      password: password,
    );
    await result.user!.sendEmailVerification();
    return 'Account created. Check your inbox to verify your email. No recordings were uploaded.';
  });
  Future<bool> reset(String email) => run(() async {
    try {
      await _auth!.sendPasswordResetEmail(email: email.trim());
    } on FirebaseAuthException catch (e) {
      if (e.code != 'user-not-found') rethrow;
    }
    return 'If that address has an account, a reset email will arrive. Check spam too.';
  });
  Future<bool> verifyEmail() => run(() async {
    await user!.sendEmailVerification();
    return 'Verification email requested. Check your inbox.';
  });
  Future<bool> refresh() => run(() async {
    await user?.reload();
    return verified ? 'Email verified.' : 'Email is not verified yet.';
  });
  Future<OAuthCredential> _googleCredential() async {
    final proof = await GoogleSignInSession.idToken();
    if (proof.token == null) throw StateError('Google sign-in cancelled');
    return GoogleAuthProvider.credential(idToken: proof.token);
  }

  Future<bool> google({
    bool link = false,
    String? selectedToken,
    String? selectedEmail,
  }) => run(() async {
    if (selectedToken != null &&
        isSignedIn &&
        email?.toLowerCase() != selectedEmail?.toLowerCase()) {
      throw StateError(
        'A different app account is already signed in. Existing account was kept.',
      );
    }
    if (selectedToken != null && isSignedIn)
      return 'Existing Google account kept.';
    final credential = selectedToken == null
        ? await _googleCredential()
        : GoogleAuthProvider.credential(idToken: selectedToken);
    if (link) {
      await user!.linkWithCredential(credential);
      return 'Google sign-in linked to this app account.';
    }
    await _auth!.signInWithCredential(credential);
    return 'Signed in with Google. Family cloud access and Calendar are separate.';
  });
  Future<bool> linkPassword(String password) => run(() async {
    if (!verified || email == null) {
      throw StateError('Email verification required');
    }
    await user!.linkWithCredential(
      EmailAuthProvider.credential(email: email!, password: password),
    );
    return 'Field Notes password linked. Your Google password was not changed.';
  });
  Future<bool> signOut() => run(() async {
    await _auth!.signOut();
    return 'Signed out. Notes remain on this phone and are visible to anyone using this app here.';
  });
  Future<bool> delete({String? password}) => run(() async {
    final current = user!;
    if (providers.contains('password')) {
      if (password == null || password.isEmpty) {
        throw StateError('Reauthentication required');
      }
      await current.reauthenticateWithCredential(
        EmailAuthProvider.credential(email: current.email!, password: password),
      );
    } else {
      await current.reauthenticateWithCredential(await _googleCredential());
    }
    await current.delete();
    return 'App account deleted. Notes on this phone and Calendar events were not deleted. Ask the owner to remove separate family access records.';
  });
}
