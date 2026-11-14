import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import 'cloud_audio_segments.dart';
import 'transcription.dart';

const dragonflyUploadsEnabled = bool.fromEnvironment(
  'DRAGONFLY_RECORDING_UPLOADS',
);

String dragonflyAccountBinding(
  String endpoint,
  String token, [
  String scope = '',
]) => sha256.convert(utf8.encode('$endpoint\n$token\n$scope')).toString();

const dragonflyConsentNotice =
    'Audio goes through the private Cloudflare service to the private Hugging Face Dragonfly service. Private access does not promise zero retention. The prototype deletes its unique working audio after decoding. Shared upload cache is eligible for cleanup after 10 minutes, checked each minute; active references are managed by the service. This is not a verified zero-retention guarantee.\n\nThis free preview accepts a complete recording up to 90 seconds. Auto, Telugu, Hindi and English settings are available. Only one clean synthetic English sample has been checked; Telugu, Hindi, mixed speech, real field recordings and long-recording accuracy are unverified. Check the words against the original audio. Shared free quota may pause work. Speaker separation is unverified. No paid fallback, summaries, splitting or truncation.\n\nAgree only for your own permitted, non-sensitive recordings. Other people must give their permission before you record or upload them. Stopping a recording only saves it. Audio is sent only when you tap Transcribe now. Disconnect stops new requests, but cannot recall audio already sent.';

const dragonflyConsentVersion = 'dragonfly-preview-2026-11-14-v1';

/// Dormant client. The app creates this with enabled=false and no credentials.
/// A future activation needs reviewed per-device consent and backend gates.
class DragonflyTranscriptionProvider implements TranscriptionProvider {
  const DragonflyTranscriptionProvider({
    this.enabled = false,
    this.consentAccepted = false,
    this.endpoint = '',
    this.token = '',
    this.noteId = '',
    this.language = 'auto',
    this.bindingScope = '',
    this.directory,
    this.accessStillAllowed,
    this.onProgress,
  });
  final bool enabled, consentAccepted;
  final String endpoint, token, noteId, language, bindingScope;
  final Directory? directory;
  final bool Function()? accessStillAllowed;
  final void Function(String)? onProgress;
  bool get allowed =>
      enabled && consentAccepted && (accessStillAllowed?.call() ?? true);
  static final Set<String> _active = {};
  static Future<Map<String, dynamic>> Function(
    String path,
    Map<String, String> headers,
    List<int>? bytes,
  )?
  debugRequest;
  @override
  String get id => 'dragonfly';
  @override
  String get displayName => 'Dragonfly (private test)';
  @override
  bool get isLocalOnly => false;
  @override
  String get languageSupport =>
      'English synthetic sample checked. Telugu, Hindi, mixed and natural long recordings unverified.';
  TranscriptResult fail(String message) => TranscriptResult(
    status: TranscriptionStatus.failed,
    providerId: id,
    error: message,
  );
  @override
  Future<TranscriptResult> transcribe(String audioPath) async {
    if (!enabled)
      return fail(
        'Dragonfly is selected as a private test option. Recording uploads are not enabled. No Dragonfly audio is sent. Choose an existing provider to transcribe.',
      );
    if (!allowed ||
        endpoint.isEmpty ||
        token.isEmpty ||
        noteId.isEmpty ||
        directory == null)
      return fail(
        'Dragonfly needs a verified connection and separate consent on this phone. No audio sent.',
      );
    if (!['auto', 'en', 'te', 'hi'].contains(language))
      return fail('Unsupported Dragonfly language setting. No audio sent.');
    final lock = '${directory!.path}:$noteId';
    if (!_active.add(lock))
      return const TranscriptResult(
        status: TranscriptionStatus.pending,
        providerId: 'dragonfly',
      );
    try {
      onProgress?.call('Preparing Dragonfly recording. Not uploaded yet.');
      final plan = await CloudWavePlan.open(audioPath);
      if (plan.durationSeconds > 90)
        return fail(
          'Dragonfly preview accepts a complete recording up to 90 seconds. No audio was sent, split or truncated. Use another provider for this recording.',
        );
      final source = (await sha256.bind(File(audioPath).openRead()).first)
          .toString();
      final safe = sha256.convert(utf8.encode(noteId)).toString();
      final file = File('${directory!.path}/dragonfly-$safe.json');
      Future<void> save(Map<String, dynamic> j) async {
        final tmp = File('${file.path}.tmp');
        await tmp.writeAsString(jsonEncode(j), flush: true);
        await tmp.rename(file.path);
      }

      Map<String, dynamic> job;
      if (await file.exists()) {
        job = Map<String, dynamic>.from(
          jsonDecode(await file.readAsString()) as Map,
        );
        if (job['account'] !=
                dragonflyAccountBinding(endpoint, token, bindingScope) ||
            job['source'] != source ||
            job['provider'] != id ||
            job['consent'] != dragonflyConsentVersion)
          return fail(
            'This Dragonfly job does not match the original account, recording or consent. Nothing was resent.',
          );
      } else {
        job = {
          'provider': id,
          'account': dragonflyAccountBinding(endpoint, token, bindingScope),
          'source': source,
          'consent': dragonflyConsentVersion,
          'language': language,
          'key': 'dragonfly-$safe',
          'state': 'ready',
          'text': '',
        };
        await save(job);
      }
      if (job['state'] == 'done')
        return TranscriptResult(
          status: TranscriptionStatus.done,
          providerId: id,
          text: job['text'] as String,
          engine: 'balasriharsha/dragonfly',
          requestedLanguage: job['language'] as String,
          speakersSeparated: false,
        );
      if ([
        'failed-final',
        'disabled',
        'invalid',
        'consent-required',
      ].contains(job['state']))
        return fail(
          job['error'] as String? ??
              'Dragonfly is paused. Original audio is kept.',
        );
      if (!allowed)
        return fail('Dragonfly access changed. No new request sent.');
      final bytes = await plan.readSegment(plan.segments().single);
      final headers = {
        'X-Note-Id': job['key'] as String,
        'X-Audio-Sha256': sha256.convert(bytes).toString(),
        'X-Audio-Language': job['language'] as String,
      };
      final fresh = job['state'] == 'ready';
      if (fresh) {
        if (!allowed)
          return fail('Dragonfly access changed. No new request sent.');
        job['state'] = 'sending';
        await save(job);
      }
      if (!allowed)
        return fail('Dragonfly access changed. No new request sent.');
      onProgress?.call(
        fresh
            ? 'Sending to Dragonfly. Keep the original recording.'
            : 'Checking the original Dragonfly result. No new upload.',
      );
      Map<String, dynamic> data;
      try {
        data = await request(
          fresh ? 'transcribe' : 'status',
          headers,
          fresh ? bytes : null,
        );
      } catch (_) {
        job['state'] = 'unknown';
        await save(job);
        return fail(
          'Dragonfly connection interrupted. Only the original result will be checked next time; no automatic upload repeat.',
        );
      }
      final status = data['status'];
      if (status == 'done') {
        if (data['engine'] != 'balasriharsha/dragonfly' ||
            data['revision'] != 'd84fdaeaf6d2c63e57f87f57f9de7c2648938ce6' ||
            data['text'] is! String ||
            (data['text'] as String).trim().isEmpty) {
          job['state'] = 'unknown';
          await save(job);
          return fail(
            'Dragonfly returned an unconfirmed model or transcript. No automatic repeat.',
          );
        }
        job['state'] = 'done';
        job['text'] = data['text'];
        await save(job);
        return TranscriptResult(
          status: TranscriptionStatus.done,
          providerId: id,
          text: data['text'] as String,
          engine: data['engine'] as String,
          requestedLanguage: job['language'] as String,
          speakersSeparated: false,
        );
      }
      if (status == 'paused-before-upload') {
        // Only this explicit pre-upload refusal makes a retry safe. Unknown/sent jobs remain status-only.
        job['state'] = 'ready';
        job['error'] = data['error'];
        await save(job);
        return fail(
          data['error'] as String? ?? 'Dragonfly free capacity is paused. Keep this recording and retry later.',
        );
      }
      if (status == 'pending') {
        job['state'] = 'pending';
        await save(job);
        return TranscriptResult(
          status: TranscriptionStatus.pending,
          providerId: id,
          error:
              'Waiting for the original Dragonfly result. No inference retry.',
          retryAfterSeconds: 45,
        );
      }
      job['state'] =
          [
            'failed-final',
            'disabled',
            'invalid',
            'consent-required',
          ].contains(status)
          ? status
          : 'unknown';
      job['error'] = data['error'] is String ? data['error'] : 'Dragonfly has no confirmed result. Original audio is kept; no automatic repeat.';
      await save(job);
      return fail(job['error'] as String);
    } catch (_) {
      return fail(
        'Could not prepare or save the Dragonfly job. Original audio is kept. Nothing is automatically resent.',
      );
    } finally {
      _active.remove(lock);
    }
  }

  Future<Map<String, dynamic>> request(
    String path,
    Map<String, String> headers,
    List<int>? bytes,
  ) async {
    if (!allowed) throw StateError('Dragonfly uploads disabled');
    if (debugRequest != null) return debugRequest!(path, headers, bytes);
    final uri = Uri.parse(endpoint);
    if (uri.scheme != 'https' ||
        uri.userInfo.isNotEmpty ||
        uri.query.isNotEmpty ||
        uri.fragment.isNotEmpty)
      throw const FormatException('Invalid backend');
    final client = HttpClient();
    try {
      final req = await client
          .postUrl(uri.resolve('/v1/dragonfly/$path'))
          .timeout(const Duration(seconds: 30));
      req.followRedirects = false;
      req.headers.set('Authorization', 'Bearer $token');
      req.headers.set('X-Dragonfly-Consent', dragonflyConsentVersion);
      req.headers.set('Content-Type', 'audio/wav');
      headers.forEach(req.headers.set);
      if (bytes != null) req.add(bytes);
      final res = await req.close().timeout(const Duration(seconds: 120));
      final chunks = <int>[];
      await for (final b in res.timeout(const Duration(seconds: 30))) {
        if (chunks.length + b.length > 131072)
          throw const FormatException('Large result');
        chunks.addAll(b);
      }
      return Map<String, dynamic>.from(jsonDecode(utf8.decode(chunks)) as Map);
    } finally {
      client.close(force: true);
    }
  }
}
