import 'package:google_sign_in/google_sign_in.dart';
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
/// testable: the title is the summary when one exists, the description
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
    final title = n.summary.isNotEmpty
        ? n.summary
        : 'Field visit - ${n.createdAt.day}/${n.createdAt.month}';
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

  /// Identity sign-in is part of the cloud request only when this build has a
  /// Google client configured.
  static bool get required => debugRequired ?? kGoogleServerClientId.isNotEmpty;

  static Future<void> ensureInitialized() => _ready ??= _initialize();

  static Future<void> _initialize() async {
    final nonce = await DeviceConnection().proofHash();
    await GoogleSignIn.instance.initialize(
      serverClientId: kGoogleServerClientId.isEmpty
          ? null
          : kGoogleServerClientId,
      nonce: nonce,
    );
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
class GoogleCalendarConnector {
  static final GoogleSignIn _signIn = GoogleSignIn.instance;

  GoogleSignInAccount? _account;

  String? get connectedEmail => _account?.email;
  String? get connectedAccountId => _account?.id;
  bool get isConnected => _account != null;

  /// Interactive connect: account picker + scope consent. User cancellation
  /// is a failure with a calm message, not a crash.
  Future<GoogleCalendarResult> connect() async {
    try {
      await GoogleSignInSession.ensureInitialized();
      _account = await _signIn.authenticate(
        scopeHint: const [kGoogleCalendarScope],
      );
      return GoogleCalendarResult.ok(connectedEmail: _account!.email);
    } on GoogleSignInException catch (e) {
      if (e.code == GoogleSignInExceptionCode.canceled) {
        return const GoogleCalendarResult.failure(
          'Sign-in was cancelled. Nothing was connected.',
        );
      }
      return GoogleCalendarResult.failure(
        'Could not connect to Google (${e.code.name}). Try again.',
      );
    } catch (_) {
      return const GoogleCalendarResult.failure(
        'Could not connect to Google. Check the connection and try again.',
      );
    }
  }

  Future<void> disconnect() async {
    _account = null;
    try {
      await _signIn.disconnect();
    } catch (_) {
      // Local state is already cleared; a failed remote sign-out is not
      // user-visible damage.
    }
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
      final auth = await account.authorizationClient.authorizeScopes(const [
        kGoogleCalendarScope,
      ]);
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
