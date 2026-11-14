import 'dart:convert';
import 'dart:io';

import 'transcription.dart';

/// Cloud transcription through the family's private Field Notes processor
/// (a Cloudflare Worker). The endpoint address is app configuration, not a
/// secret; the bearer token is per-user and issued at enrollment - no
/// shared secret is baked into the app.
///
/// Honesty rules this file keeps:
/// - Audio DOES leave the phone with this provider. isLocalOnly is false and
///   the UI must say so.
/// - A network or server failure never loses the recording: the caller keeps
///   the note in the upload queue and retries.
/// - "pending" means the server accepted the audio and is still working;
///   the app retries instead of pretending the transcript exists.
class CloudTranscriptionProvider implements TranscriptionProvider {
  CloudTranscriptionProvider({
    required this.endpoint,
    required this.token,
    this.language = 'auto',
    HttpClient Function()? clientFactory,
  }) : _clientFactory = clientFactory ?? HttpClient.new;

  /// Base URL of the private transcription service, e.g.
  /// https://field-notes-transcribe.<account>.workers.dev
  final String endpoint;

  /// Per-user bearer token issued at enrollment. Never hardcoded.
  final String token;
  final String language;

  /// Set before each send/retry: the Worker dedupes retries of the same note
  /// under this id (durable, server-side idempotency key).
  String noteId = '';

  final HttpClient Function() _clientFactory;

  /// Injectable HTTP layer so tests never touch the network.
  static Future<TranscriptResult> Function(
    Uri url,
    String token,
    String noteId,
    List<int> audioBytes,
  )?
  debugPostOverride;

  static const maxAudioBytes = 25 * 1024 * 1024; // matches the Worker cap

  @override
  String get id => 'cloud';

  @override
  String get displayName => 'Cloud transcription';

  @override
  bool get isLocalOnly => false;

  @override
  String get languageSupport =>
      'Language is detected on the server. Telugu, Hindi and English support is not yet verified on real field recordings.';

  @override
  Future<TranscriptResult> transcribe(String audioPath) async {
    final file = File(audioPath);
    if (!await file.exists()) {
      return const TranscriptResult(
        status: TranscriptionStatus.failed,
        providerId: 'cloud',
        error: 'The audio file for this note is missing on this phone.',
      );
    }
    final bytes = await file.readAsBytes();
    if (bytes.length > maxAudioBytes) {
      return const TranscriptResult(
        status: TranscriptionStatus.failed,
        providerId: 'cloud',
        error: 'This recording is too long for cloud transcription.',
      );
    }
    final url = Uri.parse('$endpoint/v1/transcribe');
    if (debugPostOverride != null) {
      return debugPostOverride!(url, token, noteId, bytes);
    }
    final client = _clientFactory();
    try {
      final req = await client.postUrl(url);
      req.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
      req.headers.set(
        HttpHeaders.contentTypeHeader,
        'application/octet-stream',
      );
      if (noteId.isNotEmpty) req.headers.set('X-Note-Id', noteId);
      req.headers.set('X-Audio-Language', language);
      // Duration is deliberately NOT sent: the Worker derives it from the
      // actual audio bytes, so client-reported numbers are never trusted
      // for budget accounting.
      req.add(bytes);
      final resp = await req.close().timeout(const Duration(minutes: 3));
      final body = await utf8.decoder.bind(resp).join();
      return _parseResponse(resp.statusCode, body);
    } on SocketException {
      return const TranscriptResult(
        status: TranscriptionStatus.failed,
        providerId: 'cloud',
        error: 'No connection. The app will retry. Check the recording in the note.',
      );
    } catch (_) {
      return const TranscriptResult(
        status: TranscriptionStatus.failed,
        providerId: 'cloud',
        error: 'Cloud transcription did not answer. The app will retry.',
      );
    } finally {
      client.close();
    }
  }

  /// Test seam for [_parseResponse] without a network round trip.
  TranscriptResult testParse(int statusCode, String body) =>
      _parseResponse(statusCode, body);

  TranscriptResult _parseResponse(int statusCode, String body) {
    Map<String, dynamic> j;
    try {
      j = jsonDecode(body) as Map<String, dynamic>;
    } catch (_) {
      return TranscriptResult(
        status: TranscriptionStatus.failed,
        providerId: 'cloud',
        error:
            'Unexpected answer from the transcription service ($statusCode).',
      );
    }
    final status = j['status'] as String? ?? 'failed';
    if (statusCode == 200 && status == 'done') {
      if ((j['text'] as String? ?? '').trim().isEmpty) {
        return const TranscriptResult(
          status: TranscriptionStatus.failed,
          providerId: 'cloud',
          error: 'No usable transcript was returned. Your earlier words and audio were kept.',
        );
      }
      return TranscriptResult(
        status: TranscriptionStatus.done,
        providerId: 'cloud',
        text: j['text'] as String? ?? '',
        timedTranscript: j['vtt'] as String? ?? '',
        summary: j['summary'] as String? ?? '',
        speakersSeparated: j['speakers'] is bool ? j['speakers'] as bool : null,
        engine: j['engine'] as String? ?? '',
        requestedLanguage: j['requestedLanguage'] as String? ?? 'unknown',
      );
    }
    if (statusCode == 202 || status == 'pending') {
      return const TranscriptResult(
        status: TranscriptionStatus.pending,
        providerId: 'cloud',
      );
    }
    return TranscriptResult(
      status: TranscriptionStatus.failed,
      providerId: 'cloud',
      error:
          j['error'] as String? ??
          'Cloud transcription failed ($statusCode). The app will retry.',
    );
  }
}

/// Persisted queue of notes waiting on cloud transcription. The queue file
/// keeps the note id, its state and the last error, so an app restart never
/// loses track of a recording that was sent but not finished. Retry policy:
/// pending and failed entries are retried on app start and on demand; a
/// note leaves the queue only when its transcript is saved.
class UploadQueueStore {
  /// [dir] is the app's documents directory in the app, a temp dir in tests.
  UploadQueueStore({required Directory dir}) : _dir = dir;

  final Directory _dir;

  Future<File> _file() async => File('${_dir.path}/upload_queue.json');

  Future<Map<String, String>> load() async {
    try {
      final f = await _file();
      if (!await f.exists()) return {};
      final j = jsonDecode(await f.readAsString()) as Map<String, dynamic>;
      return j.map((k, v) => MapEntry(k, v as String));
    } catch (_) {
      return {};
    }
  }

  Future<void> save(Map<String, String> states) async {
    final f = await _file();
    final tmp = File('${f.path}.tmp');
    await tmp.writeAsString(jsonEncode(states), flush: true);
    await tmp.rename(f.path);
  }
}
