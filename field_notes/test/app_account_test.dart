import 'dart:async';

import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:field_notes/app_account.dart';
import 'package:field_notes/google_calendar.dart';

class TestUser extends Fake implements User {
  bool sent = false, deleted = false, reauth = false;
  AuthCredential? linked;
  @override
  String get email => 'sample@example.invalid';
  @override
  bool get emailVerified => true;
  @override
  List<UserInfo> get providerData => [];
  @override
  Future<void> sendEmailVerification([
    ActionCodeSettings? actionCodeSettings,
  ]) async {
    sent = true;
  }

  @override
  Future<void> delete() async {
    deleted = true;
  }

  @override
  Future<UserCredential> reauthenticateWithCredential(
    AuthCredential credential,
  ) async {
    reauth = true;
    return TestCredential(this);
  }

  @override
  Future<UserCredential> linkWithCredential(AuthCredential credential) async {
    linked = credential;
    return TestCredential(this);
  }
}

class TestCredential extends Fake implements UserCredential {
  TestCredential(this.user);
  @override
  final User user;
}

class TestAuth extends Fake implements FirebaseAuth {
  TestUser? current;
  String? resetEmail, signinEmail;
  final changes = StreamController<User?>.broadcast();
  @override
  Stream<User?> userChanges() => changes.stream;
  bool signedout = false;
  Object? error;
  @override
  User? get currentUser => current;
  @override
  Future<UserCredential> createUserWithEmailAndPassword({
    required String email,
    required String password,
  }) async {
    if (error != null) throw error!;
    current = TestUser();
    return TestCredential(current!);
  }

  @override
  Future<UserCredential> signInWithEmailAndPassword({
    required String email,
    required String password,
  }) async {
    signinEmail = email;
    if (error != null) throw error!;
    current = TestUser();
    return TestCredential(current!);
  }

  @override
  Future<void> sendPasswordResetEmail({
    required String email,
    ActionCodeSettings? actionCodeSettings,
  }) async {
    resetEmail = email;
    if (error != null) throw error!;
  }

  @override
  Future<void> signOut() async {
    signedout = true;
    current = null;
  }

  @override
  Future<UserCredential> signInWithCredential(AuthCredential credential) async {
    current = TestUser();
    return TestCredential(current!);
  }
}

void main() {
  tearDown(() {
    GoogleSignInSession.debugIdToken = null;
  });
  test(
    'app account create verifies email; no note or calendar interface',
    () async {
      final f = TestAuth();
      final a = AppAccount(auth: f);
      expect(
        await a.create(' sample@example.invalid ', 'synthetic-not-real'),
        isTrue,
      );
      expect(f.current!.sent, isTrue);
      expect(a.message, contains('No recordings were uploaded'));
    },
  );
  test('password login trims email, signout does not delete account', () async {
    final f = TestAuth();
    final a = AppAccount(auth: f);
    await a.signIn(' sample@example.invalid ', 'synthetic-not-real');
    expect(f.signinEmail, 'sample@example.invalid');
    final u = f.current!;
    await a.signOut();
    expect(u.deleted, isFalse);
    expect(a.message, contains('Notes remain'));
  });
  test('reset unknown email does not disclose account existence', () async {
    final f = TestAuth()..error = FirebaseAuthException(code: 'user-not-found');
    final a = AppAccount(auth: f);
    expect(await a.reset('sample@example.invalid'), isTrue);
    expect(a.message, startsWith('If that address'));
  });
  test('credential collision never retries by merging', () async {
    final f = TestAuth()
      ..error = FirebaseAuthException(
        code: 'account-exists-with-different-credential',
      );
    final a = AppAccount(auth: f);
    expect(
      await a.signIn('sample@example.invalid', 'synthetic-not-real'),
      isFalse,
    );
    expect(a.message, contains('not merged'));
    expect(f.current, isNull);
  });
  test('link only while logged in and using Google proof', () async {
    final u = TestUser();
    final f = TestAuth()..current = u;
    final a = AppAccount(auth: f);
    GoogleSignInSession.debugIdToken = () async => 'synthetic-test-token';
    expect(await a.google(link: true), isTrue);
    expect(u.linked?.providerId, 'google.com');
  });
  test('deletion requires recent Google proof before delete', () async {
    final u = TestUser();
    final a = AppAccount(auth: TestAuth()..current = u);
    GoogleSignInSession.debugIdToken = () async => null;
    expect(await a.delete(), isFalse);
    expect(u.deleted, isFalse);
    GoogleSignInSession.debugIdToken = () async => 'synthetic-test-token';
    expect(await a.delete(), isTrue);
    expect(u.reauth, isTrue);
    expect(u.deleted, isTrue);
  });
  test('network failures and quotas have calm messages', () {
    expect(
      AppAccount.errorText(
        FirebaseAuthException(code: 'network-request-failed'),
      ),
      contains('No connection'),
    );
    expect(
      AppAccount.errorText(FirebaseAuthException(code: 'too-many-requests')),
      contains('Wait'),
    );
  });
}
