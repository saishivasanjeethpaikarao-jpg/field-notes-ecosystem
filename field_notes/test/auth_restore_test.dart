import 'package:google_sign_in_platform_interface/google_sign_in_platform_interface.dart';

import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:field_notes/app_account.dart';
import 'package:field_notes/google_calendar.dart';

import 'app_account_test.dart' show TestAuth, TestUser;

class TestGooglePlatform extends GoogleSignInPlatform {
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('Unexpected platform call');
  final requests = <AuthorizationRequestDetails>[];
  @override
  Future<ClientAuthorizationTokenData?> clientAuthorizationTokensForScopes(
    ClientAuthorizationTokensForScopesParameters params,
  ) async {
    requests.add(params.request);
    return const ClientAuthorizationTokenData(
      accessToken: 'synthetic-platform-token',
    );
  }
}

void main() {
  const identity = CalendarIdentity(
    'stable-google-id',
    'sample@example.invalid',
  );
  setUp(() => SharedPreferences.setMockInitialValues({}));
  test(
    'Firebase restored user notifies Settings without opening account page',
    () async {
      final auth = TestAuth()..current = TestUser();
      final a = AppAccount(auth: auth);
      var changes = 0;
      a.addListener(() => changes++);
      await a.initialize();
      expect(a.isSignedIn, isTrue);
      expect(a.initialized, isTrue);
      expect(changes, greaterThan(0));
      auth.current = null;
      auth.changes.add(null);
      await Future<void>.delayed(Duration.zero);
      expect(a.isSignedIn, isFalse);
      expect(changes, greaterThan(1));
      a.dispose();
    },
  );
  test('real platform adapter binds saved account and exact scope with UI explicitly forbidden', () async {
    SharedPreferences.setMockInitialValues({
      GoogleCalendarConnector.savedAccountKey: identity.id,
      GoogleCalendarConnector.savedEmailKey: identity.email,
    });
    final original = GoogleSignInPlatform.instance;
    final platform = TestGooglePlatform();
    GoogleSignInPlatform.instance = platform;
    addTearDown(() => GoogleSignInPlatform.instance = original);
    final c = GoogleCalendarConnector(prepare: () async {});
    await c.restore();
    expect(c.isConnected, isTrue);
    final request = platform.requests.single;
    expect(request.email, identity.email);
    expect(request.userId, identity.id);
    expect(request.scopes, [kGoogleCalendarScope]);
    expect(request.promptIfUnauthorized, isFalse);
    c.dispose();
  });
  test('Calendar survives connector/process restart; restores exact account without UI', () async {
    final prompts = <bool>[];
    final first = GoogleCalendarConnector(
      prepare: () async {},
      selectAccount: () async => identity,
      authorize: (account, prompt) async {
        expect(account.id, identity.id);
        prompts.add(prompt);
        return 'synthetic-test-token';
      },
    );
    expect((await first.connect()).succeeded, isTrue);
    first.dispose();
    final second = GoogleCalendarConnector(
      prepare: () async {},
      selectAccount: () {
        fail('Startup must never show sign-in');
      },
      authorize: (account, prompt) async {
        expect(account.email, identity.email);
        expect(account.id, identity.id);
        prompts.add(prompt);
        return 'synthetic-test-token';
      },
    );
    await second.restore();
    expect(second.connectedEmail, identity.email);
    expect(prompts, [true, false]);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getKeys(), {
      GoogleCalendarConnector.savedAccountKey,
      GoogleCalendarConnector.savedEmailKey,
    });
    expect(
      prefs.getKeys().map(prefs.get),
      isNot(contains('synthetic-test-token')),
    );
    second.dispose();
  });
  test('Revoked grant never prompts on startup and keeps identity for explicit reconnect', () async {
    SharedPreferences.setMockInitialValues({
      GoogleCalendarConnector.savedAccountKey: identity.id,
      GoogleCalendarConnector.savedEmailKey: identity.email,
    });
    final c = GoogleCalendarConnector(
      prepare: () async {},
      authorize: (a, prompt) async {
        expect(prompt, isFalse);
        return null;
      },
    );
    await c.restore();
    expect(c.isConnected, isFalse);
    expect(c.status, contains('renew permission'));
    expect(
      (await SharedPreferences.getInstance()).getString(
        GoogleCalendarConnector.savedAccountKey,
      ),
      identity.id,
    );
    c.dispose();
  });
  test(
    'Network restore failure can retry without losing saved account',
    () async {
      SharedPreferences.setMockInitialValues({
        GoogleCalendarConnector.savedAccountKey: identity.id,
        GoogleCalendarConnector.savedEmailKey: identity.email,
      });
      var attempts = 0;
      final c = GoogleCalendarConnector(
        prepare: () async {},
        authorize: (a, prompt) async {
          expect(prompt, isFalse);
          if (attempts++ == 0) throw Exception('offline');
          return 'synthetic';
        },
      );
      await c.restore();
      expect(c.status, contains('saved connection is kept'));
      await c.restore();
      expect(c.isConnected, isTrue);
      c.dispose();
    },
  );
  test('Explicit disconnect wins over an in-flight restore and stays disconnected after restart', () async {
    SharedPreferences.setMockInitialValues({
      GoogleCalendarConnector.savedAccountKey: identity.id,
      GoogleCalendarConnector.savedEmailKey: identity.email,
    });
    final token = Completer<String?>();
    final c = GoogleCalendarConnector(
      prepare: () async {},
      authorize: (a, p) => token.future,
      disconnectGoogle: () async {},
    );
    final restoration = c.restore();
    await Future<void>.delayed(Duration.zero);
    await c.disconnect();
    token.complete('synthetic');
    await restoration;
    expect(c.isConnected, isFalse);
    c.dispose();
    final next = GoogleCalendarConnector(
      prepare: () {
        fail('No restore after disconnect');
      },
    );
    await next.restore();
    expect(next.isConnected, isFalse);
    next.dispose();
  });
  test('No old saved identity means no sign-in chooser or permission request at startup', () async {
    final c = GoogleCalendarConnector(
      prepare: () {
        fail('No startup OAuth for old or disconnected install');
      },
    );
    await c.restore();
    expect(c.isConnected, isFalse);
    c.dispose();
  });
}
