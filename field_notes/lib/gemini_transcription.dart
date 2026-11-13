import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import 'cloud_audio_segments.dart';
import 'cloud_speech_job.dart';
import 'transcription.dart';

const geminiConsentVersion = 'gemini-unpaid-2026-11-13-v1';

class GeminiTranscriptionProvider implements TranscriptionProvider {
  static Future<Map<String, dynamic>> Function(
    String path,
    Map<String, String> headers,
    List<int>? bytes,
  )?
  debugRequest;

  GeminiTranscriptionProvider({
    required this.endpoint,
    required this.token,
    required this.noteId,
    required this.directory,
    required this.language,
    this.deliberateNewRun = false,
  });
  final String endpoint, token, noteId, language;
  final Directory directory;
  final bool deliberateNewRun;
  @override
  String get id => 'gemini';
  @override
  String get displayName => 'Gemini transcription';
  @override
  bool get isLocalOnly => false;
  @override
  String get languageSupport =>
      'Auto supports Telugu, Hindi, English and mixed speech. Only one short Telugu sample has been checked; review all words against the audio.';

  static Future<Map<String, dynamic>> request({
    required String endpoint,
    required String token,
    required String path,
    Map<String, String> headers = const {},
    List<int>? bytes,
  }) async {
    if (debugRequest != null) return debugRequest!(path, headers, bytes);
    final client = HttpClient();
    try {
      final req = await client
          .postUrl(Uri.parse('$endpoint/v1/gemini/$path'))
          .timeout(const Duration(seconds: 30));
      req.headers.set('Authorization', 'Bearer $token');
      req.headers.set('X-Gemini-Consent', geminiConsentVersion);
      req.headers.set('Content-Type', 'audio/wav');
      headers.forEach(req.headers.set);
      if (bytes != null) req.add(bytes);
      final res = await req.close().timeout(const Duration(seconds: 190));
      final body = await utf8.decoder
          .bind(res)
          .join()
          .timeout(const Duration(seconds: 30));
      final parsed = Map<String, dynamic>.from(jsonDecode(body) as Map);
      return parsed;
    } finally {
      client.close();
    }
  }

  static Future<void> cancelRemaining(Directory dir, String noteId) async {
    final safe = sha256.convert(utf8.encode(noteId)).toString();
    final store = CloudSpeechJobStore(File('${dir.path}/gemini-$safe.json'));
    final jobs = await store.load();
    if (jobs.isEmpty) return;
    jobs.last.cancelUnsent();
    await store.save(jobs);
  }

  @override
  Future<TranscriptResult> transcribe(String audioPath) async {
    final safe = sha256.convert(utf8.encode(noteId)).toString();
    final store = CloudSpeechJobStore(
      File('${directory.path}/gemini-$safe.json'),
    );
    CloudSpeechJob? currentJob;
    TranscriptResult fail(String message) => TranscriptResult(
      status: TranscriptionStatus.failed,
      providerId: id,
      error: message,
      text: currentJob == null ? '' : _text(currentJob),
    );
    try {
      final plan = await CloudWavePlan.open(audioPath);
      final source = (await sha256.bind(File(audioPath).openRead()).first)
          .toString();
      final existing = await store.load();
      CloudSpeechJob job;
      if (existing.isEmpty || (existing.last.completed && deliberateNewRun)) {
        job = CloudSpeechJob.create(
          noteId: noteId,
          consentVersion: geminiConsentVersion,
          language: language,
          sourceSha256: source,
          plan: plan.segments(),
        );
        // Previous results remain in the archive; cap no history silently.
        existing.add(job);
        await store.save(existing);
      } else {
        job = existing.last;
      }
      currentJob = job;
      if (job.sourceSha256 != source)
        return fail(
          'The original audio changed. This job is paused, and no segment was sent.',
        );
      // An interrupted send queries its existing result only, never uploads again.
      job.recoverAfterRestart();
      await store.save(existing);
      for (final s in job.segments.where(
        (s) => s.state == SegmentState.unknown,
      )) {
        final bytes = await plan.readSegment(
          AudioSegment(job.segments.indexOf(s), s.startFrame, s.endFrame),
        );
        final data = await request(
          endpoint: endpoint,
          token: token,
          path: 'status',
          headers: {
            'X-Note-Id': s.key,
            'X-Audio-Sha256': sha256.convert(bytes).toString(),
            'X-Audio-Language': job.language,
          },
        );
        if (data['status'] == 'done')
          job.markComplete(s.key, data['text'] as String? ?? '');
        else
          return fail(
            data['error'] as String? ?? 'A previous segment has no confirmed result. Its audio is kept. It will not be sent again automatically.',
          );
        await store.save(existing);
      }
      if (job.completed) return _complete(job);
      job.resumeUnsent();
      final segment = job.nextReady;
      if (segment == null)
        return fail(
          'This transcription was canceled or needs review. All source audio is kept.',
        );
      final index = job.segments.indexOf(segment);
      final bytes = await plan.readSegment(plan.segments()[index]);
      job.markSending(segment.key);
      await store.save(existing);
      Map<String, dynamic> data;
      try {
        data = await request(
          endpoint: endpoint,
          token: token,
          path: 'transcribe',
          headers: {
            'X-Note-Id': segment.key,
            'X-Audio-Sha256': sha256.convert(bytes).toString(),
            'X-Audio-Language': job.language,
          },
          bytes: bytes,
        );
      } catch (_) {
        job.recoverAfterRestart();
        await store.save(existing);
        return fail(
          'Connection interrupted after sending a segment. No automatic repeat. Audio and completed sections are kept; tap Transcribe now to check its existing result.',
        );
      }
      final status = data['status'];
      if (status == 'done') {
        job.markComplete(segment.key, data['text'] as String? ?? '');
        await store.save(existing);
        if (job.completed) return _complete(job);
        return _pending(
          job,
          65,
          '${job.completedCount}/${job.segments.length} sections complete. Keep Field Notes open to continue; closing preserves progress.',
        );
      }
      if (status == 'wait' || status == 'quota') {
        // Server promises these states occurred before inference dispatch.
        segment.state = SegmentState.ready;
        job.pauseUnsent();
        await store.save(existing);
        if (status == 'quota')
          return fail(
            'Shared free allowance paused. ${job.completedCount}/${job.segments.length} sections complete. All remaining audio is kept. Tap Transcribe now after the next Pacific day to resume.',
          );
        return _pending(
          job,
          (data['retryAfterSeconds'] as num?)?.toInt() ?? 65,
          'Shared speech service is busy. ${job.completedCount}/${job.segments.length} sections complete; waiting before the next section.',
        );
      }
      if ([
        'disabled',
        'invalid',
        'consent-required',
        'failed',
      ].contains(status)) {
        // These are verified pre-dispatch refusals; no automatic resume.
        segment.state = SegmentState.paused;
        await store.save(existing);
        return fail(
          data['error'] as String? ?? 'Gemini needs a connection or consent check. Audio and progress are kept.',
        );
      }
      job.recoverAfterRestart();
      await store.save(existing);
      return fail(
        data['error'] as String? ?? 'This section has no confirmed transcript and will not be sent again automatically. Completed sections and full audio are kept.',
      );
    } catch (e) {
      return fail(
        e is FormatException ? '${e.message} Original audio is kept.' : 'Could not prepare or save this speech job. No completed text or original audio was deleted.',
      );
    }
  }

  TranscriptResult _pending(CloudSpeechJob j, int seconds, String message) =>
      TranscriptResult(
        status: TranscriptionStatus.pending,
        providerId: id,
        text: _text(j),
        error: message,
        retryAfterSeconds: seconds < 5 ? 5 : seconds,
        engine: 'gemini-3.5-transcribe',
        requestedLanguage: j.language,
      );
  TranscriptResult _complete(CloudSpeechJob j) => TranscriptResult(
    status: TranscriptionStatus.done,
    providerId: id,
    text: _text(j),
    engine: 'gemini-3.5-transcribe',
    requestedLanguage: j.language,
    speakersSeparated: false,
  );
  String _text(CloudSpeechJob j) => j.segments
      .where((s) => s.state == SegmentState.complete)
      .map((s) {
        final a = Duration(milliseconds: (s.startFrame / 16).round());
        final b = Duration(milliseconds: (s.endFrame / 16).round());
        String time(Duration d) =>
            '${d.inMinutes}:${(d.inSeconds % 60).toString().padLeft(2, '0')}';
        // No blind overlap deduplication or generative merging.
        return j.segments.length == 1
            ? s.text
            : '[${time(a)}-${time(b)}; overlapping boundary, check repeated words]\n${s.text}';
      })
      .join('\n\n');
}
