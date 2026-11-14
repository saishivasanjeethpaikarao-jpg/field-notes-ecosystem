/// Pluggable transcription for Field Notes.
///
/// A provider turns a note's audio file into text. The default provider does
/// nothing: notes stay audio-only until the user picks and configures a real
/// one. No provider in this file contacts a network API; cloud providers
/// (e.g. a Groq Whisper endpoint) plug in behind this same interface later,
/// only after the user approves the endpoint, its authentication and quota.
library;

enum TranscriptionStatus { notAvailable, pending, done, failed }

class TranscriptResult {
  final TranscriptionStatus status;
  final String timedTranscript;
  final String text; // empty unless status == done
  final String summary; // short useful lines; empty when none was made
  final String? error; // set when status == failed
  final String providerId;
  final bool? speakersSeparated;
  final String engine;
  final String requestedLanguage;
  final int retryAfterSeconds;

  const TranscriptResult({
    required this.status,
    required this.providerId,
    this.text = '',
    this.timedTranscript = '',
    this.summary = '',
    this.error,
    this.speakersSeparated,
    this.engine = '',
    this.requestedLanguage = 'unknown',
    this.retryAfterSeconds = 45,
  });

  Map<String, dynamic> toJson() => {
    'status': status.name,
    'providerId': providerId,
    'text': text,
    'timedTranscript': timedTranscript,
    'summary': summary,
    'error': error,
    'speakersSeparated': speakersSeparated,
    'engine': engine,
    'requestedLanguage': requestedLanguage,
    'retryAfterSeconds': retryAfterSeconds,
  };

  static TranscriptResult fromJson(Map<String, dynamic> j) => TranscriptResult(
    status: TranscriptionStatus.values.firstWhere(
      (s) => s.name == (j['status'] as String? ?? 'notAvailable'),
      orElse: () => TranscriptionStatus.notAvailable,
    ),
    providerId: j['providerId'] as String? ?? 'none',
    text: j['text'] as String? ?? '',
    timedTranscript: j['timedTranscript'] as String? ?? '',
    summary: j['summary'] as String? ?? '',
    error: j['error'] as String?,
    speakersSeparated: j['speakersSeparated'] as bool?,
    engine: j['engine'] as String? ?? '',
    requestedLanguage: j['requestedLanguage'] as String? ?? 'unknown',
    retryAfterSeconds: j['retryAfterSeconds'] as int? ?? 45,
  );
}

abstract class TranscriptionProvider {
  /// Stable id stored on results, e.g. 'none', 'whisper-cpp-local'.
  String get id;

  /// Shown in settings when the user picks a provider.
  String get displayName;

  /// True when audio never leaves the device. Surfaced honestly in the UI:
  /// a cloud provider must say so.
  bool get isLocalOnly;

  /// Language handling the provider supports. Field recordings mix Telugu,
  /// Hindi and English, so auto-detection is a hard requirement for any
  /// real provider; this string describes it in plain words.
  String get languageSupport;

  Future<TranscriptResult> transcribe(String audioPath);
}

/// Default: no transcription. Notes stay audio-only and the app says so
/// instead of pretending.
class NoTranscriptionProvider implements TranscriptionProvider {
  const NoTranscriptionProvider();

  @override
  String get id => 'none';

  @override
  String get displayName => 'No transcription (audio only)';

  @override
  bool get isLocalOnly => true;

  @override
  String get languageSupport => 'Not applicable - nothing is transcribed';

  @override
  Future<TranscriptResult> transcribe(String audioPath) async =>
      const TranscriptResult(
        status: TranscriptionStatus.notAvailable,
        providerId: 'none',
      );
}

/// Single place the app asks for transcription, so swapping providers is a
/// one-line change in settings, not a rewrite.
class TranscriptionService {
  TranscriptionService({TranscriptionProvider? provider})
    : provider = provider ?? const NoTranscriptionProvider();

  final TranscriptionProvider provider;

  Future<TranscriptResult> transcribeNote(String audioPath) =>
      provider.transcribe(audioPath);
}
