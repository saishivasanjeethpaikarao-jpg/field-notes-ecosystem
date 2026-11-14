import 'package:flutter/foundation.dart';
import 'package:google_sign_in/google_sign_in.dart';
import 'package:google_sign_in_platform_interface/google_sign_in_platform_interface.dart'
    as platform;
import 'package:googleapis/calendar/v3.dart' as cal;
import 'package:extension_google_sign_in_as_googleapis_auth/extension_google_sign_in_as_googleapis_auth.dart';

import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import 'device_connection.dart';
import 'note.dart';

/// Web-application OAuth client ID of the Field Notes Google project. The
/// Android credential flow requires it as serverClientId. Supplied at build
/// time (--dart-define=FIELD_NOTES_GOOGLE_SERVER_CLIENT_ID=...); it is a
/// public identifier, not a secret.
const kGoogleServerClientId = String.fromEnvironment(
  'FIELD_NOTES_GOOGLE_SERVER_CLIENT_ID',
);

/// The Google section in Settings exists only when a client ID was supplied
/// at build time. No ID, no half-working button.
const kGoogleCalendarConfigured = kGoogleServerClientId != '';

/// Dedicated per-app calendar scope: the app can only see calendars it
/// created itself, never the family's other calendars.
const kGoogleCalendarScope =
    'https://www.googleapis.com/auth/calendar.app.created';

/// Name of the app-created calendar events land in.
const kFieldNotesCalendarName = 'Field Notes';

/// What an inserted calendar event looks like for one note. Pure and
/// testable: the title uses the recording date, the description
/// carries the details, and the event spans the recording window.
class NoteCalendarEvent {
  NoteCalendarEvent({
    required this.title,
    required this.description,
    required this.start,
    required this.end,
  });

  final String title;
  final String description;
  final DateTime start;
  final DateTime end;

  static NoteCalendarEvent build(Note n) {
    final title = 'Field visit - ${n.createdAt.day}/${n.createdAt.month}';
    final parts = <String>[
      if (n.details.isNotEmpty) n.details,
      'Recorded with Field Notes (${n.durationSec ~/ 60} min).',
    ];
    return NoteCalendarEvent(
      title: title,
      description: parts.join('\n\n'),
      start: n.createdAt,
      end: n.createdAt.add(Duration(seconds: n.durationSec)),
    );
  }
}

/// Outcome of a Google call. Failures are honest messages, never exceptions
/// leaking to the UI.
class GoogleCalendarResult {
  const GoogleCalendarResult.ok({this.connectedEmail})
    : succeeded = true,
      error = null;
  const GoogleCalendarResult.failure(this.error)
    : succeeded = false,
      connectedEmail = null;

  final bool succeeded;
  final String? connectedEmail;
  final String? error;
}

/// google_sign_in may be initialized exactly once per process. The nonce it is
/// given is this install's proof hash. The service requires the signed token
/// to echo it. Actual Android nonce behavior still needs native verification;
/// this is not hardware attestation or single-use replay protection.
class GoogleSignInSession {
  static Future<void>? _ready;
  static Future<String?> Function()? debugIdToken;
  static bool? debugRequired;
  static Future<({String token, String id, String email})> Function()?
  debugSetup;

  /// Identity sign-in is part of the cloud request only when this build has a
  /// Google client configured.
  static bool get required => debugRequired ?? kGoogleServerClientId.isNotEmpty;

  static Future<void> ensureInitialized() =>
      _ready ??= _initialize().catchError((Object e) {
        _ready = null;
        throw e;
      });

  static Future<void> _initialize() async {
    final nonce = await DeviceConnection().proofHash();
    await GoogleSignIn.instance.initialize(
      serverClientId: kGoogleServerClientId.isEmpty
          ? null
          : kGoogleServerClientId,
      nonce: nonce,
    );
  }

  /// One explicit chooser for app sign-in and the selected setup services.
  /// The proof stays in memory; consumers must preserve the selected identity.
  static Future<({String token, String id, String email})>
  selectForSetup() async {
    if (debugSetup != null) return debugSetup!();
    await ensureInitialized();
    final account = await GoogleSignIn.instance.authenticate();
    final token = account.authentication.idToken;
    if (token == null || token.isEmpty)
      throw StateError(
        'Google did not return sign-in proof. No services were connected.',
      );
    return (token: token, id: account.id, email: account.email);
  }

  /// Identity only: no Calendar scope is requested here. Returns the Google ID
  /// token, or a calm failure message. The token is sent only to the family
  /// service with the access request and is never stored or logged.
  static Future<({String? token, String? error})> idToken() async {
    try {
      if (debugIdToken != null) {
        final t = await debugIdToken!();
        return t == null
            ? (
                token: null,
                error: 'Google sign-in was cancelled. Nothing was requested.',
              )
            : (token: t, error: null);
      }
      await ensureInitialized();
      final account = await GoogleSignIn.instance.authenticate();
      final token = account.authentication.idToken;
      if (token == null || token.isEmpty) {
        return (
          token: null,
          error:
              'Google did not return a sign-in proof. Nothing was requested.',
        );
      }
      return (token: token, error: null);
    } on GoogleSignInException catch (e) {
      return (
        token: null,
        error: e.code == GoogleSignInExceptionCode.canceled
            ? 'Google sign-in was cancelled. Nothing was requested.'
            : 'Could not sign in with Google (${e.code.name}). Nothing was requested.',
      );
    } catch (_) {
      return (
        token: null,
        error: 'Could not sign in with Google. Nothing was requested.',
      );
    }
  }
}

/// Sign-in + dedicated-calendar access behind [kGoogleCalendarConfigured].
/// Platform behaviour cannot be unit-tested here; on-device verification
/// happens after the console configuration lands.
/// Only non-secret account identifiers are saved. Google Play services owns
/// tokens and refresh. Never use attemptLightweightAuthentication here: the
/// Android implementation may show an account chooser during app startup.
class CalendarIdentity {
  const CalendarIdentity(this.id, this.email);
  final String id, email;
}

class GoogleCalendarConnector extends ChangeNotifier {
  GoogleCalendarConnector({
    this.prepare,
    this.authorize,
    this.selectAccount,
    this.disconnectGoogle,
  });
  final Future<void> Function()? prepare;
  final Future<String?> Function(CalendarIdentity, bool)? authorize;
  final Future<CalendarIdentity> Function()? selectAccount;
  final Future<void> Function()? disconnectGoogle;
  static const savedAccountKey = 'field-notes-calendar-connected-account-v1';
  static const savedEmailKey = 'field-notes-calendar-connected-email-v1';
  static final GoogleSignIn _signIn = GoogleSignIn.instance;
  CalendarIdentity? _account;
  bool restoring = false, _disposed = false;
  String status = '';
  int _generation = 0;
  Future<void>? _restoration;
  Future<void> _writes = Future<void>.value();
  Future<void> _persist(Future<void> Function() action) {
    final next = _writes.then((_) => action());
    _writes = next.catchError((Object _) {});
    return next;
  }

  String? get connectedEmail => _account?.email;
  String? get connectedAccountId => _account?.id;
  bool get isConnected => _account != null;
  void _emit() {
    if (!_disposed) notifyListeners();
  }

  Future<String?> _token(
    CalendarIdentity account, {
    required bool prompt,
  }) async {
    if (authorize != null) return authorize!(account, prompt);
    final result = await platform.GoogleSignInPlatform.instance
        .clientAuthorizationTokensForScopes(
          platform.ClientAuthorizationTokensForScopesParameters(
            request: platform.AuthorizationRequestDetails(
              scopes: const [kGoogleCalendarScope],
              userId: account.id,
              email: account.email,
              promptIfUnauthorized: prompt,
            ),
          ),
        );
    return result?.accessToken;
  }

  Future<void> restore() =>
      _restoration ??= _restoreSaved().whenComplete(() => _restoration = null);
  Future<void> _restoreSaved() async {
    if (_disposed) return;
    restoring = true;
    _emit();
    final generation = _generation;
    try {
      final prefs = await SharedPreferences.getInstance();
      final id = prefs.getString(savedAccountKey),
          email = prefs.getString(savedEmailKey);
      if (id == null || email == null) return;
      final account = CalendarIdentity(id, email);
      await (prepare?.call() ?? GoogleSignInSession.ensureInitialized());
      final token = await _token(account, prompt: false);
      if (generation != _generation || _disposed) return;
      if (token != null) {
        _account = account;
        status = '';
      } else {
        _account = null;
        status = 'Reconnect Calendar to renew permission. Your calendar and events are kept.';
      }
    } catch (_) {
      if (generation == _generation && !_disposed) status = 'Could not restore Calendar now. Your saved connection is kept; try again when online.';
    } finally {
      restoring = false;
      _emit();
    }
  }

  Future<GoogleCalendarResult> connect({
    CalendarIdentity? selectedIdentity,
  }) async {
    try {
      final generation = ++_generation;
      await (prepare?.call() ?? GoogleSignInSession.ensureInitialized());
      final CalendarIdentity account;
      if (selectedIdentity != null) {
        if (_account != null && _account!.id != selectedIdentity.id)
          throw StateError(
            'A different Calendar account is already connected.',
          );
        account = selectedIdentity;
      } else if (selectAccount != null) {
        account = await selectAccount!();
      } else {
        final google = await _signIn.authenticate(
          scopeHint: const [kGoogleCalendarScope],
        );
        account = CalendarIdentity(google.id, google.email);
      }
      // A scope hint does not grant Calendar permission. Connect succeeds only
      // once the exact dedicated-calendar scope is granted by the user.
      if (await _token(account, prompt: true) == null)
        throw StateError('Permission not granted');
      if (generation != _generation || _disposed)
        throw StateError('Connection changed');
      final prefs = await SharedPreferences.getInstance();
      await _persist(() async {
        if (generation != _generation || _disposed)
          throw StateError('Connection changed');
        if (!await prefs.setString(savedEmailKey, account.email) ||
            !await prefs.setString(savedAccountKey, account.id))
          throw StateError('Could not save connection');
      });
      if (generation != _generation || _disposed)
        throw StateError('Connection changed');
      _account = account;
      status = '';
      _emit();
      return GoogleCalendarResult.ok(connectedEmail: account.email);
    } on GoogleSignInException catch (e) {
      return GoogleCalendarResult.failure(
        e.code == GoogleSignInExceptionCode.canceled
            ? 'Sign-in was cancelled. Nothing was connected.'
            : 'Could not connect to Google. Try again.',
      );
    } catch (_) {
      return const GoogleCalendarResult.failure(
        'Could not connect to Google. Check the connection and try again.',
      );
    }
  }

  Future<void> disconnect() async {
    _generation++;
    _account = null;
    status = '';
    final prefs = await SharedPreferences.getInstance();
    await _persist(() async {
      await prefs.remove(savedAccountKey);
      await prefs.remove(savedEmailKey);
    });
    _emit();
    try {
      await (disconnectGoogle?.call() ?? _signIn.disconnect());
    } catch (_) {}
  }

  @override
  void dispose() {
    _disposed = true;
    _generation++;
    super.dispose();
  }

  /// Inserts the note's event into the app-created "Field Notes" calendar,
  /// creating that calendar on first use. Returns the event link on success.
  Future<GoogleCalendarResult> addEventFor(
    Note n, {
    NoteCalendarEvent? reviewed,
  }) async {
    final account = _account;
    if (account == null) {
      return const GoogleCalendarResult.failure(
        'Google Calendar is not connected yet.',
      );
    }
    http.Client? client;
    try {
      final token = await _token(account, prompt: true);
      if (token == null) throw StateError('Calendar permission required');
      final auth = GoogleSignInClientAuthorization(accessToken: token);
      client = auth.authClient(scopes: const [kGoogleCalendarScope]);
      if (_account?.id != account.id) {
        throw StateError('Google account changed; review again');
      }
      final api = cal.CalendarApi(client);

      // calendar.app.created does NOT authorize calendarList.list. Keep the
      // returned secondary calendar ID under this Google account's stable ID.
      final prefs = await SharedPreferences.getInstance();
      await saveReviewedCalendarEvent(
        api,
        prefs,
        account.id,
        reviewed ?? NoteCalendarEvent.build(n),
        noteId: n.id,
      );
      return const GoogleCalendarResult.ok();
    } catch (_) {
      return const GoogleCalendarResult.failure(
        'Calendar save could not be confirmed. Check Calendar before trying again to avoid a duplicate. The note is unchanged.',
      );
    } finally {
      client?.close();
    }
  }
}

/// Narrow-scope writer. No calendar list or primary-calendar access.
Future<void> saveReviewedCalendarEvent(
  cal.CalendarApi api,
  SharedPreferences prefs,
  String accountId,
  NoteCalendarEvent spec, {
  required String noteId,
}) async {
  if (spec.title.trim().isEmpty || !spec.end.isAfter(spec.start)) {
    throw ArgumentError('Review a title and a valid start/end before saving');
  }
  final key = 'fieldNotesCalendarId.$accountId';
  var calendarId = prefs.getString(key);
  if (calendarId == null) {
    final created = await api.calendars.insert(
      cal.Calendar(summary: kFieldNotesCalendarName),
    );
    calendarId = created.id;
    if (calendarId == null) throw StateError('No calendar ID returned');
    if (!await prefs.setString(key, calendarId)) {
      throw StateError('Calendar ID could not be saved');
    }
  }
  final eventId =
      'fn${sha256.convert(utf8.encode(jsonEncode([noteId, spec.title, spec.description, spec.start.toUtc().toIso8601String(), spec.end.toUtc().toIso8601String()])))}';
  final event = cal.Event(
    id: eventId,
    summary: spec.title,
    description: spec.description,
    start: cal.EventDateTime(dateTime: spec.start.toUtc(), timeZone: 'UTC'),
    end: cal.EventDateTime(dateTime: spec.end.toUtc(), timeZone: 'UTC'),
  );
  try {
    await api.events.insert(event, calendarId);
  } on cal.DetailedApiRequestError catch (e) {
    if (e.status == 404) await prefs.remove(key);
    rethrow;
  }
}
