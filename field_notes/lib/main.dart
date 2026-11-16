import 'pages/google_setup_page.dart';

import 'package:shared_preferences/shared_preferences.dart';

import 'notes_draft.dart';

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:intl/intl.dart';
import 'package:path_provider/path_provider.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:record/record.dart';
import 'package:share_plus/share_plus.dart';

import 'cloud_transcription.dart';
import 'gemini_transcription.dart';
import 'dragonfly_transcription.dart';
import 'local_whisper.dart';
import 'local_audio_job.dart';
import 'notifications.dart';
import 'permission_setup.dart';
import 'recording_service.dart';
import 'pages/notes_page.dart';
import 'fn_theme.dart';
import 'pages/record_page.dart';
import 'pages/settings_page.dart';

import 'package:android_intent_plus/android_intent.dart';

import 'google_calendar.dart';
import 'app_account.dart';
import 'pages/account_page.dart';
import 'pages/calendar_review.dart';
import 'note.dart';
import 'note_media.dart';
import 'speaker_job.dart';
import 'review_screen.dart';
import 'token_store.dart';
import 'transcription.dart';
import 'transfer.dart';
import 'note_export.dart';
import 'recording_guard.dart';
import 'recording_task_handler.dart';
import 'recording_stopper.dart';
import 'device_connection.dart';
import 'whisper_models.dart';

/// The family's private transcription service. This address is app
/// configuration, not a secret - the per-phone bearer token is issued at
/// enrollment and lives in OS secure storage, never in this file.
const kCloudEndpoint =
    'https://field-notes-transcribe.saishivasanjeethpaikarao.workers.dev';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  FlutterForegroundTask.initCommunicationPort();
  FlutterForegroundTask.init(
    androidNotificationOptions: AndroidNotificationOptions(
      channelId: 'field_notes_recording',
      channelName: 'Field Notes recording',
      channelDescription: 'Shown while a field note is being recorded.',
      channelImportance: NotificationChannelImportance.LOW,
      priority: NotificationPriority.LOW,
    ),
    iosNotificationOptions: const IOSNotificationOptions(),
    foregroundTaskOptions: ForegroundTaskOptions(
      eventAction: ForegroundTaskEventAction.repeat(5000),
      autoRunOnBoot: false,
      allowWakeLock: true,
      allowWifiLock: false,
    ),
  );
  runApp(const FieldNotesApp());
}

String formatDuration(int sec) =>
    '${(sec ~/ 60).toString().padLeft(2, '0')}:${(sec % 60).toString().padLeft(2, '0')}';

/// Persists simple app settings (which transcription provider is active).
class SettingsStore {
  SettingsStore({Directory? dir}) : _dir = dir;

  final Directory? _dir;

  Future<File> _file() async {
    final dir = _dir ?? await getApplicationDocumentsDirectory();
    return File('${dir.path}/settings.json');
  }

  Future<Map<String, String>> load() async {
    try {
      final f = await _file();
      if (!await f.exists()) return {};
      final j = jsonDecode(await f.readAsString()) as Map<String, dynamic>;
      return j.map((k, v) => MapEntry(k, v.toString()));
    } catch (_) {
      return {};
    }
  }

  /// Merges into the stored map: callers only pass the keys they own, so
  /// profile/provider/consent keys written by other flows survive.
  Future<void> save(Map<String, String> settings) async {
    final merged = await load();
    merged.addAll(settings);
    final f = await _file();
    final tmp = File('${f.path}.tmp');
    await tmp.writeAsString(jsonEncode(merged));
    await tmp.rename(f.path);
  }
}

/// Marker file written while a recording is in progress. If the app is
/// killed before stopping, the marker plus the surviving audio file let the
/// next launch offer the recording back as a recovered note.
class RecordingSession {
  RecordingSession({Directory? dir}) : _dir = dir;

  final Directory? _dir;

  Future<File> _markerFile() async {
    final dir = _dir ?? await getApplicationDocumentsDirectory();
    return File('${dir.path}/recording.json');
  }

  Future<void> mark(String audioPath, DateTime startedAt) async {
    final f = await _markerFile();
    await f.writeAsString(
      jsonEncode({
        'audioPath': audioPath,
        'startedAt': startedAt.toIso8601String(),
      }),
    );
  }

  Future<void> clear() async {
    try {
      final f = await _markerFile();
      if (await f.exists()) await f.delete();
    } catch (_) {}
  }

  /// Returns a recovered note when an interrupted recording left usable
  /// audio, otherwise null. Valid markers clear only after note persistence.
  Future<Note?> recover() async {
    try {
      final f = await _markerFile();
      if (!await f.exists()) return null;
      final j = jsonDecode(await f.readAsString()) as Map<String, dynamic>;
      final audioPath = j['audioPath'] as String? ?? '';
      final audio = File(audioPath);
      if (audioPath.isEmpty || !audio.existsSync() || audio.lengthSync() == 0) {
        await clear();
        return null;
      }
      return Note(
        id: 'recovered-${DateTime.tryParse(j['startedAt'] as String? ?? '')?.microsecondsSinceEpoch ?? 0}',
        createdAt:
            DateTime.tryParse(j['startedAt'] as String? ?? '') ??
            DateTime.now(),
        type: 'Field Visit',
        audioPath: audioPath,
        durationSec: 0, // unknown after a kill
        recovered: true,
      );
    } catch (_) {
      return null;
    }
  }
}

/// The one place the app's look is defined, so the golden-test harness can
/// build the exact same theme instead of a copy that silently drifts.
ThemeData buildFieldNotesTheme({String? fontFamily}) {
  const brand = Color(0xFF1B5E20); // deep field green
  final scheme = ColorScheme.fromSeed(seedColor: brand);
  return ThemeData(
    colorScheme: scheme,
    useMaterial3: true,
    fontFamily: fontFamily,
    fontFamilyFallback: const ['NotoSansTelugu', 'NotoSansDevanagari'],
    scaffoldBackgroundColor: FnColors.background,
    appBarTheme: AppBarTheme(
      centerTitle: false,
      backgroundColor: FnColors.background,
      surfaceTintColor: Colors.transparent,
      titleTextStyle: TextStyle(
        color: brand,
        fontSize: 24,
        fontWeight: FontWeight.w600,
        fontFamily: fontFamily,
      ),
    ),
    cardTheme: CardThemeData(
      color: FnColors.card,
      elevation: 0,
      shape: FnShape.card,
      clipBehavior: Clip.antiAlias,
    ),
    snackBarTheme: const SnackBarThemeData(
      behavior: SnackBarBehavior.floating,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.all(Radius.circular(12)),
      ),
    ),
    dialogTheme: DialogThemeData(
      backgroundColor: FnColors.card,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
    ),
    bottomSheetTheme: const BottomSheetThemeData(
      backgroundColor: FnColors.card,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
    ),
    progressIndicatorTheme: const ProgressIndicatorThemeData(
      color: FnColors.primary,
    ),
  );
}

class FieldNotesApp extends StatelessWidget {
  const FieldNotesApp({super.key});
  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Field Notes',
      debugShowCheckedModeBanner: false,
      theme: buildFieldNotesTheme(),
      home: const NotesHomePage(),
    );
  }
}

class NotesHomePage extends StatefulWidget {
  /// How long after a 202 "already being transcribed" the app polls again
  /// WITHOUT re-uploading: the Worker returns the stored result when done.
  @visibleForTesting
  static Duration pendingRetryDelay = const Duration(seconds: 45);

  const NotesHomePage({
    super.key,
    @visibleForTesting this.debugNotes,
    @visibleForTesting this.debugDirectory,
    @visibleForTesting this.debugRecording = false,
    @visibleForTesting this.debugPocketMode = true,
    @visibleForTesting this.debugInitialTab,
    @visibleForTesting this.debugAppAccount,
    @visibleForTesting this.debugCalendar,
  });

  final List<Note>? debugNotes;
  final AppAccount? debugAppAccount;
  final GoogleCalendarConnector? debugCalendar;
  final Directory? debugDirectory;
  final bool debugRecording;
  final bool debugPocketMode;

  /// Test-only: land on a tab other than Notes (0 = Record, 2 = Settings).
  final int? debugInitialTab;

  @override
  State<NotesHomePage> createState() => _NotesHomePageState();
}

class _NotesHomePageState extends State<NotesHomePage>
    with WidgetsBindingObserver {
  final AudioRecorder _recorder = AudioRecorder();
  late final NoteStore _store = NoteStore(dir: widget.debugDirectory);
  late final NoteStore _trashStore = NoteStore(
    dir: widget.debugDirectory,
    fileName: 'trash.json',
  );
  final RecordingSession _session = RecordingSession();
  late final SettingsStore _settings = SettingsStore(
    dir: widget.debugDirectory,
  );
  final WhisperModelManager _modelManager = WhisperModelManager();
  List<Note> _notes = [];
  List<Note> _trash = [];
  final Map<String, int> _noteGeneration = {};
  bool _recording = false;
  bool _pocketMode = false; // foreground service confirmed running
  int _elapsedSec = 0;
  Timer? _timer;
  DateTime? _startedAt;

  /// Serializes every recorder press: exactly one start/stop operation is
  /// ever in flight, and a stop pressed mid-start is honored the moment
  /// native capture is live. Without this, repeated taps raced a single
  /// AudioRecorder, the foreground service and the session journal, and a
  /// late-finishing start could silently undo a stop.
  final RecordingGuard _recordingGuard = RecordingGuard();

  final _notifications = FieldNotesNotifications();
  late final _appAccount = widget.debugAppAccount ?? AppAccount();
  final _pendingRetryTimers = <String, Timer>{};
  final _speechPauseGeneration = <String, int>{};

  void _schedulePendingRetry(Note n, {int? seconds}) {
    if (_pendingRetryTimers.containsKey(n.id)) return;
    _pendingRetryTimers[n.id] = Timer(
      seconds == null
          ? NotesHomePage.pendingRetryDelay
          : Duration(seconds: seconds),
      () {
        _pendingRetryTimers.remove(n.id);
        if (mounted && _cloudStates[n.id] == 'pending') {
          _transcribeNote(n, silent: true);
        }
      },
    );
  }

  void _cancelPendingRetry(String noteId) {
    _pendingRetryTimers.remove(noteId)?.cancel();
  }

  String _providerId = 'none';
  String _speechLanguage = 'auto';
  bool _geminiConsent = false;
  bool _dragonflyConsent = false;
  String _dragonflyScope = '';
  int _cloudAccessGeneration = 0;
  bool get _dragonflyEnabled => dragonflyUploadsEnabled;
  String _connectionState = '';
  bool _connectionBusy = false;
  bool _cloudConsent = false;
  String _profileName = '';
  List<String> _profileLanguages = const [];
  bool _managedConnection = false;
  String _cloudEndpoint = '';
  String _cloudToken = '';
  final TokenStore _tokenStore = SecureTokenStore();
  UploadQueueStore? _queue;
  Map<String, String> _cloudStates = {}; // note id -> 'pending' | error text
  final Map<String, bool> _modelInstalled = {}; // per whisper model id
  String? _downloadingModelId;
  double? _downloadProgress; // null = not downloading
  String? _transcribingNoteId;
  final Set<String> _activeTranscriptions = {};

  bool get _cloudConfigured =>
      _cloudEndpoint.isNotEmpty && _cloudToken.isNotEmpty;

  TranscriptionProvider get _provider {
    if (_providerId == 'dragonfly')
      return const DragonflyTranscriptionProvider();
    if (_providerId == 'gemini')
      return GeminiTranscriptionProvider(
        endpoint: _cloudEndpoint,
        token: _cloudToken,
        noteId: '',
        directory: widget.debugDirectory ?? Directory(''),
        language: _speechLanguage,
      );
    if (_providerId == 'cloud') {
      if (_cloudConfigured) {
        return CloudTranscriptionProvider(
          endpoint: _cloudEndpoint,
          token: _cloudToken,
          language: _speechLanguage,
        );
      }
      // Selected but not connected yet: behave like no provider and let the
      // settings page explain, never pretend a transcript can happen.
      return const NoTranscriptionProvider();
    }
    for (final m in whisperModelCatalog) {
      if (_providerId == m.id) {
        return LocalWhisperProvider(
          manager: _modelManager,
          model: m,
          language: _speechLanguage,
        );
      }
    }
    return const NoTranscriptionProvider();
  }

  @override
  void initState() {
    super.initState();
    // Stop pressed on the recording notification: same guarded path as the
    // in-app button. Only meaningful while this isolate is alive; if the
    // app process is gone, the ongoing-recording recovery flow takes over
    // on next launch instead.
    FlutterForegroundTask.addTaskDataCallback(_onTaskData);
    WidgetsBinding.instance.addObserver(this);
    _appAccount.addListener(_identityChanged);
    _googleCalendar.addListener(_identityChanged);
    if (widget.debugNotes == null) _restoreIdentity();
    if (widget.debugNotes != null) {
      _notes = widget.debugNotes!;
      _recording = widget.debugRecording;
      _pocketMode = widget.debugPocketMode;
      if (widget.debugRecording) {
        _recordingGuard.beginStart();
        _recordingGuard.startCompleted();
      }
    } else {
      _initNotes();
    }
  }

  void _identityChanged() {
    if (mounted) setState(() {});
  }

  Future<void> _restoreIdentity() async {
    try {
      await _appAccount.initialize();
    } catch (_) {
      if (mounted) setState(() {});
    }
    if (kGoogleCalendarConfigured) await _googleCalendar.restore();
  }

  Future<void> _initNotes() async {
    await _notifications.init();
    final notes = await _store.load();
    final settings = await _settings.load();
    final trash = await _trashStore.load();
    notes.removeWhere((n) => trash.any((t) => t.id == n.id));
    await _rescheduleReminders(notes);
    final installed = <String, bool>{};
    for (final m in whisperModelCatalog) {
      try {
        installed[m.id] = await _modelManager.isInstalled(m);
      } catch (_) {}
    }
    final recovered = await _session.recover();
    final docs = await getApplicationDocumentsDirectory();
    _queue = UploadQueueStore(dir: docs);
    final queued = await _queue!.load();
    // The bearer token comes from OS secure storage, never settings.json.
    String cloudToken = '';
    try {
      cloudToken = await _tokenStore.read() ?? '';
    } catch (_) {}
    setState(() {
      _notes = notes;
      _trash = trash;
      _providerId = settings['provider'] ?? 'none';
      final language = settings['speechLanguage'] ?? 'auto';
      _speechLanguage = ['auto', 'te', 'hi', 'en'].contains(language)
          ? language
          : 'auto';
      _profileName = settings['profileName'] ?? '';
      _profileLanguages = (settings['profileLanguages'] ?? '')
          .split(',')
          .map((e) => e.trim())
          .where((e) => e.isNotEmpty)
          .toList();
      _geminiConsent = settings['geminiConsent'] == geminiConsentVersion;
      _dragonflyScope = settings['dragonflyScope'] ?? '';
      _dragonflyConsent =
          settings['dragonflyConsent'] == dragonflyConsentVersion &&
          settings['dragonflyAccount'] ==
              dragonflyAccountBinding(
                kCloudEndpoint,
                cloudToken,
                _dragonflyScope,
              );
      _cloudConsent = settings['cloudConsent'] == 'true';
      _managedConnection = settings['deviceConnection'] == 'true';
      _cloudEndpoint = cloudToken.isNotEmpty ? kCloudEndpoint : '';
      _cloudToken = cloudToken;
      _cloudStates = queued;
      _modelInstalled.addAll(installed);
      if (recovered != null &&
          !_notes.any((n) => n.audioPath == recovered.audioPath) &&
          !_trash.any((n) => n.audioPath == recovered.audioPath))
        _notes.insert(0, recovered);
    });
    if (_cloudConsent && (_managedConnection || !_cloudConfigured))
      await _checkDeviceConnection();
    try {
      final recoveredPhotos = await NoteMediaStore().recover(
        _notes,
        () => _store.save(_notes),
      );
      if (recoveredPhotos > 0 && mounted) {
        setState(() {});
        _snack('Recovered $recoveredPhotos photo(s) into the note.');
      }
    } catch (_) {
      _snack(
        'An interrupted photo could not be recovered. Open the note and add it again.',
      );
    }
    if (mounted && await AppPermissions.needsSetup()) {
      await Navigator.of(context).push<void>(
        MaterialPageRoute(builder: (_) => const PermissionSetupPage()),
      );
    }
    if (mounted &&
        kGoogleCalendarConfigured &&
        (await SharedPreferences.getInstance()).getBool(googleSetupKey) !=
            true) {
      await _openGoogleSetup();
    }
    await retryCloudQueue();
    if (recovered != null) {
      _snack('Recovered a recording from before the app closed.');
      try {
        await _store.save(_notes);
        await _session.clear();
      } catch (_) {
        _snack(
          'Recovered audio is on the phone, but the note list could not be saved.',
        );
      }
    }
  }

  void _onTaskData(Object data) {
    if (data == kStopRecordingButtonId &&
        _recordingGuard.acceptsNotificationStop) {
      _onRecordPressed();
    }
  }

  @override
  void dispose() {
    _appAccount.removeListener(_identityChanged);
    _googleCalendar.removeListener(_identityChanged);
    _appAccount.dispose();
    _googleCalendar.dispose();
    FlutterForegroundTask.removeTaskDataCallback(_onTaskData);
    WidgetsBinding.instance.removeObserver(this);
    for (final t in _pendingRetryTimers.values) {
      t.cancel();
    }
    _pendingRetryTimers.clear();
    _timer?.cancel();
    _recorder.dispose();
    super.dispose();
  }

  Future<bool> _startForegroundService() => startRecordingService();

  /// Every recorder-button press funnels through here. Transitional states
  /// swallow extra presses; a stop pressed while starting is remembered.
  void _onRecordPressed() {
    switch (_recordingGuard.phase) {
      case RecordPhase.idle:
        unawaited(_startRecording());
      case RecordPhase.recording:
        unawaited(_stopRecording());
      case RecordPhase.starting:
        // Remember it: when capture goes live we shut it down immediately.
        if (_recordingGuard.requestStop() == false) setState(() {});
      case RecordPhase.stopping:
        break; // already settling; the button shows progress
    }
  }

  Future<void> _startRecording() async {
    _stopper = null; // fresh stop settlement per session
    if (!_recordingGuard.beginStart()) return; // a transition owns the button
    setState(() {}); // immediate "Starting" feedback on the first press
    var captureLive = false;
    try {
      final mic = await AppPermissions.requestOnce(Permission.microphone);
      if (!mic.isGranted) {
        _recordingGuard.startAborted();
        if (mounted) setState(() {});
        _snack(
          'Microphone access is off. Allow it in phone Settings > Apps > Field Notes > Permissions.',
        );
        return;
      }
      final notif = await AppPermissions.requestOnce(Permission.notification);
      if (!notif.isGranted) {
        _snack(
          'Notifications are off. Recording controls may be hidden. You can allow notifications in phone settings.',
        );
      }
      final dir = await getApplicationDocumentsDirectory();
      // WAV 16 kHz mono: playable everywhere and directly transcribable
      // on-device (AAC would need a codec step we do not ship).
      final path =
          '${dir.path}/rec_${DateTime.now().millisecondsSinceEpoch}.wav';
      // Order matters on Android 14+: the microphone foreground service must
      // be running before capture starts, or background mic access is cut.
      final serviceOk = await _startForegroundService();
      try {
        await _recorder.start(
          const RecordConfig(
            encoder: AudioEncoder.wav,
            sampleRate: 16000,
            numChannels: 1,
          ),
          path: path,
        );
        captureLive = true;
      } catch (_) {
        try {
          await FlutterForegroundTask.stopService();
        } catch (_) {}
        _recordingGuard.startAborted();
        if (mounted) setState(() {});
        _snack('Recording failed to start. Nothing was captured.');
        return;
      }
      if (_recordingGuard.consumeStopRequestedDuringStart()) {
        // He pressed stop while we were starting: settle native capture and
        // the service NOW. Whatever was captured is PRESERVED by default -
        // cancelling must never silently throw his audio away.
        try {
          await _recorder.stop();
        } catch (_) {}
        try {
          await FlutterForegroundTask.stopService();
        } catch (_) {}
        _recordingGuard.startAborted();
        if (mounted) setState(() {});
        await _preserveCancelledStart(path);
        return;
      }
      _startedAt = DateTime.now();
      await _session.mark(path, _startedAt!);
      _elapsedSec = 0;
      _timer?.cancel();
      _timer = Timer.periodic(const Duration(seconds: 1), (_) {
        if (mounted && _startedAt != null)
          setState(
            () =>
                _elapsedSec = DateTime.now().difference(_startedAt!).inSeconds,
          );
      });
      _recordingGuard.startCompleted();
      setState(() {
        _recording = true;
        _pocketMode = serviceOk;
      });
      if (!serviceOk) {
        _snack(
          'Background recording is unavailable. Keep the screen on for this one.',
        );
      }
    } catch (_) {
      // Any unexpected failure before capture settled must not leave the
      // mic, the service or the button stuck.
      if (captureLive) {
        try {
          await _recorder.stop();
        } catch (_) {}
      }
      try {
        await FlutterForegroundTask.stopService();
      } catch (_) {}
      _recordingGuard.startAborted();
      if (mounted) setState(() {});
      _snack('Recording failed to start. Nothing was captured.');
    }
  }

  /// A stop requested during start still leaves the captured audio on the
  /// phone as a normal note (deletable like any other). Only an empty file
  /// is discarded.
  Future<void> _preserveCancelledStart(String path) async {
    final audio = File(path);
    if (audio.existsSync() && audio.lengthSync() > 0) {
      final note = Note(
        id: DateTime.now().millisecondsSinceEpoch.toString(),
        createdAt: DateTime.now(),
        type: 'Field Visit',
        audioPath: path,
        durationSec: _elapsedSec,
      );
      setState(() => _notes.insert(0, note));
      try {
        await _store.save(_notes);
        _snack('Recording cancelled. The partial audio was kept as a note.');
      } catch (_) {
        _snack('Audio is kept on the phone, but the note list failed to save.');
      }
    } else {
      _snack('Recording cancelled before any audio was captured.');
    }
  }

  /// Settles the native stop exactly once per recording session: routes
  /// late completions, deduplicates retried presses onto the same native
  /// call, and keeps errored stops honest. Fresh instance per session.
  RecordingStopper? _stopper;

  Future<void> _stopRecording() async {
    if (!_recordingGuard.requestStop()) return; // only from `recording`
    setState(() {}); // "Stopping" feedback
    _timer?.cancel();
    _timer = null;
    final stopper = _stopper ??= RecordingStopper(
      stopNative: _recorder.stop,
      onSettled: _finishStop,
      onUnknown: _enterUnknownStopState,
    );
    await stopper.requestStop();
  }

  /// The native stop timed out or threw: capture state is UNKNOWN and the
  /// mic may still be hot. Do not stop the foreground service, do not
  /// claim the stop worked, keep counting, and return the button to the
  /// recording state so he can retry.
  void _enterUnknownStopState() {
    if (!mounted) return;
    _timer ??= Timer.periodic(const Duration(seconds: 1), (_) {
      setState(() => _elapsedSec++);
    });
    _recordingGuard.stopFailed();
    setState(() {});
    _snack(
      'Stop did not finish. The recorder may still be on - tap the red button again.',
    );
  }

  /// Runs exactly once per session (guaranteed by the stopper), after the
  /// native stop has settled: service off, guard completes, audio kept.
  Future<void> _finishStop(String? path) async {
    if (!mounted) return;
    _timer?.cancel();
    _timer = null;
    try {
      await FlutterForegroundTask.stopService();
    } catch (_) {}
    _recordingGuard.stopCompleted();
    setState(() {
      _recording = false;
      _pocketMode = false;
    });
    if (path == null) {
      await _session.clear();
      _snack('The recording could not be saved. Nothing was kept.');
      return;
    }
    final audio = File(path);
    if (!audio.existsSync() || audio.lengthSync() == 0) {
      await _session.clear();
      _snack('Recording failed. No audio was captured.');
      return;
    }
    final note = Note(
      id: DateTime.now().millisecondsSinceEpoch.toString(),
      createdAt: _startedAt ?? DateTime.now(),
      type: 'Field Visit',
      audioPath: path,
      durationSec: _elapsedSec,
    );
    setState(() => _notes.insert(0, note));
    try {
      await _store.save(_notes);
      await _session.clear();
      _snack('Note saved with its audio.');
    } catch (_) {
      _snack('Audio is kept on the phone, but the note list failed to save.');
    }
    // The recording is safe; now let him check and correct the note.
    if (mounted) await _openReview(note);
  }

  Future<void> _shareNote(Note n) async {
    if (!audioAvailable(n)) {
      _snack('The audio file for this note is missing from the phone.');
      return;
    }
    final text = n.transcript.isEmpty ? '(not transcribed yet)' : n.transcript;
    final extra = n.details.isEmpty ? '' : '\nAdded details: ${n.details}';
    await Share.shareXFiles(
      [XFile(n.audioPath)],
      text:
          'Field Visit - ${DateFormat('d MMM yyyy h:mm a').format(n.createdAt)}\n$text$extra',
    );
  }

  /// Saves a copy of the recording wherever the user chooses (system
  /// document picker - Downloads, Drive, etc). Returns without a message
  /// when the user cancels the picker.
  Future<void> _saveCopyNote(Note n) async {
    if (!audioAvailable(n)) {
      _snack('The audio file for this note is missing from the phone.');
      return;
    }
    try {
      final bytes = await File(n.audioPath).readAsBytes();
      final ext = n.audioPath.toLowerCase().endsWith('.m4a') ? 'm4a' : 'wav';
      final name =
          'Field Visit ${DateFormat('d MMM yyyy h-mm a').format(n.createdAt)}.$ext';
      final saved = await FilePicker.platform.saveFile(
        dialogTitle: 'Save a copy of the recording',
        fileName: name,
        type: FileType.custom,
        allowedExtensions: [ext],
        bytes: bytes,
      );
      if (saved != null) _snack('Copy saved.');
    } catch (_) {
      _snack('Could not save a copy on this phone.');
    }
  }

  /// Reminders are restored after reboot by the plugin's boot receiver, and
  /// re-armed here on every launch as a second path. OS limits: inexact
  /// alarms can be late under battery saving, and some phone makers block
  /// boot receivers for apps that were force-stopped, so a missed reminder
  /// is surfaced as overdue rather than assumed delivered.
  Future<void> _rescheduleReminders(List<Note> notes) async {
    final now = DateTime.now();
    for (final n in notes) {
      final at = n.reminderAt;
      if (at == null) continue;
      if (!at.isAfter(now)) {
        // Overdue (phone was off or the alarm was dropped). Never cleared
        // silently: the note keeps its time, the review screen shows it as
        // overdue, and one notification says it was missed.
        await _notifications.notifyMissedReminder(
          _reminderNotificationId(n),
          _reminderTitle(n),
          at,
        );
        continue;
      }
      final title =
          'Field visit - ${DateFormat('d MMM, h:mm a').format(n.createdAt)}';
      await _notifications.scheduleNoteReminder(
        _reminderNotificationId(n),
        title,
        at,
      );
    }
  }

  String _reminderTitle(Note n) =>
      'Field visit - ${DateFormat('d MMM, h:mm a').format(n.createdAt)}';

  /// Stable notification id for a note's reminder. String hash codes in
  /// Dart are content-based, so this survives restarts; reminders and
  /// transcript notifications live in disjoint id ranges.
  int _reminderNotificationId(Note n) => 100000 + (n.id.hashCode & 0x3fffffff);

  /// Bumped on every setState so pushed detail pages rebuild with live state.
  final ValueNotifier<int> _rev = ValueNotifier<int>(0);

  @override
  void setState(VoidCallback fn) {
    super.setState(fn);
    _rev.value++;
  }

  void _openTranscriptionSettings() {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => ValueListenableBuilder<int>(
          valueListenable: _rev,
          builder: (_, __, ___) => TranscriptionSettingsPage(
            providerId: _providerId,
            dragonflyEnabled: _dragonflyEnabled,
            dragonflyConsent: _dragonflyConsent,
            onRevokeDragonfly: _revokeDragonfly,
            speechLanguage: _speechLanguage,
            onSetSpeechLanguage: _setSpeechLanguage,
            cloudConfigured: _cloudConfigured,
            onConnectDevice: _connectDevice,
            onCheckConnection: _cloudConsent ? _checkDeviceConnection : null,
            connectionState: _connectionState,
            connectionBusy: _connectionBusy,
            onUnlinkCloud: _unlinkCloud,
            modelInstalled: _modelInstalled,
            downloadingModelId: _downloadingModelId,
            downloadProgress: _downloadProgress,
            onSetProvider: (id) => _setProvider(id),
            onDownloadModel: (m) => _downloadModel(m),
          ),
        ),
      ),
    );
  }

  late final GoogleCalendarConnector _googleCalendar =
      widget.debugCalendar ?? GoogleCalendarConnector();

  String get _setupStatus =>
      'App: ${_appAccount.email ?? "Not signed in"}\nCloud: ${_cloudConfigured
          ? "Connected"
          : _connectionState.isEmpty
          ? "Not connected"
          : _connectionState}\nCalendar: ${_googleCalendar.connectedEmail ?? "Not connected"}';

  Future<void> _openGoogleSetup() async {
    try {
      await _appAccount.initialize();
    } catch (_) {}
    await _googleCalendar.restore();
    if (!mounted) return;
    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (_) => GoogleSetupPage(
          initialStatus: _setupStatus,
          connect: (cloud, calendar) async {
            try {
              final selected = await GoogleSignInSession.selectForSetup();
              if (!mounted) return 'Setup stopped. Existing notes are kept.';
              if ((_appAccount.isSignedIn &&
                      _appAccount.email?.toLowerCase() !=
                          selected.email.toLowerCase()) ||
                  (calendar &&
                      _googleCalendar.isConnected &&
                      _googleCalendar.connectedAccountId != selected.id)) {
                return 'You selected ${selected.email}, but another account is already connected. Nothing was switched. Keep that account or change it deliberately in Settings.\n$_setupStatus';
              }
              if (!await _appAccount.google(
                selectedToken: selected.token,
                selectedEmail: selected.email,
              )) {
                return '${_appAccount.message ?? "App sign-in did not finish."}\n$_setupStatus';
              }
              final keptCloud = cloud && _cloudConfigured;
              if (cloud && !_cloudConfigured && mounted)
                await _connectDevice(selectedIdToken: selected.token);
              String calendarResult = '';
              if (calendar && !_googleCalendar.isConnected && mounted) {
                final result = await _googleCalendar.connect(
                  selectedIdentity: CalendarIdentity(
                    selected.id,
                    selected.email,
                  ),
                );
                if (!result.succeeded) calendarResult = '\n${result.error}';
              }
              return 'Selected account: ${selected.email}\n$_setupStatus$calendarResult${keptCloud ? "\nExisting cloud connection kept; its account was not rechecked." : ""}\nNo recording was uploaded and no Calendar event was created.';
            } catch (_) {
              return 'Google setup did not finish or was cancelled. Existing notes and connections are kept.\n$_setupStatus';
            }
          },
        ),
      ),
    );
  }

  Future<void> _connectGoogleCalendar() async {
    final result = await _googleCalendar.connect();
    if (!mounted) return;
    setState(() {});
    _snack(
      result.succeeded
          ? 'Connected as ${result.connectedEmail}.'
          : result.error!,
    );
  }

  Future<void> _openAccount() async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => AccountPage(
          account: _appAccount,
          beforeLeaving: () async {
            if ((_managedConnection || _cloudConfigured || _dragonflyConsent) &&
                !await _unlinkCloud())
              return false;
            await _googleCalendar.disconnect();
            if (mounted) setState(() {});
            return true;
          },
        ),
      ),
    );
    if (mounted) setState(() {});
  }

  Future<void> _disconnectGoogleCalendar() async {
    if (_managedConnection && !await _unlinkCloud()) return;
    await _googleCalendar.disconnect();
    if (!mounted) return;
    setState(() {});
    _snack('Google Calendar disconnected. Cloud access is unlinked.');
  }

  /// Hands the visit to the phone's calendar app via an INSERT intent:
  /// the calendar app shows a prefilled editor and the user confirms there.
  /// No sign-in or permission needed; false when nothing handles it.
  Future<bool> _addNoteToCalendar(Note n) async {
    final spec = NoteCalendarEvent.build(n);
    if (_googleCalendar.isConnected) {
      final reviewedAccountId = _googleCalendar.connectedAccountId;
      final reviewed = await reviewCalendarEvent(
        context,
        spec,
        email: _googleCalendar.connectedEmail!,
      );
      if (reviewed == null) return true;
      if (reviewedAccountId != _googleCalendar.connectedAccountId) {
        if (mounted)
          _snack(
            'Google account changed. Review the event again before saving.',
          );
        return true;
      }
      final result = await _googleCalendar.addEventFor(n, reviewed: reviewed);
      if (mounted)
        _snack(
          result.succeeded
              ? 'Saved to your Field Notes Google Calendar.'
              : result.error!,
        );
      return true;
    }
    if (kIsWeb || !Platform.isAndroid) return false;
    try {
      final intent = AndroidIntent(
        action: 'android.intent.action.INSERT',
        data: 'content://com.android.calendar/events',
        arguments: <String, dynamic>{
          'title': spec.title,
          'description': spec.description,
          'beginTime': spec.start.millisecondsSinceEpoch,
          'endTime': spec.end.millisecondsSinceEpoch,
        },
      );
      await intent.launch();
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<bool> _setNoteReminder(Note n, DateTime when) async {
    final title =
        'Field visit - ${DateFormat('d MMM, h:mm a').format(n.createdAt)}';
    final ok = await _notifications.scheduleNoteReminder(
      _reminderNotificationId(n),
      title,
      when,
    );
    if (!ok) return false;
    n.reminderAt = when;
    try {
      await _store.save(_notes);
    } catch (_) {
      // Persistence failed: undo the OS schedule so state stays honest.
      await _notifications.cancelNoteReminder(_reminderNotificationId(n));
      n.reminderAt = null;
      _snack('Could not save the reminder. Nothing was scheduled.');
      return false;
    }
    return true;
  }

  Future<void> _clearNoteReminder(Note n) async {
    n.reminderAt = null;
    await _notifications.cancelNoteReminder(_reminderNotificationId(n));
    try {
      await _store.save(_notes);
    } catch (_) {
      _snack('Reminder cancelled, but saving the note list failed.');
    }
  }

  Future<void> _openReview(Note n) async {
    final isWav = n.audioPath.toLowerCase().endsWith('.wav');
    final reviewProvider =
        n.speechProgress.isNotEmpty && n.speechJobProvider.isNotEmpty
        ? n.speechJobProvider
        : _providerId;
    final canTranscribe =
        (reviewProvider != 'dragonfly' ||
            (_dragonflyEnabled && _dragonflyConsent && _cloudConfigured)) &&
        !n.speechJobCanceled &&
        ((reviewProvider == 'cloud' ||
                reviewProvider == 'gemini' ||
                reviewProvider == 'dragonfly')
            ? _cloudConfigured
            : reviewProvider != 'none' && isWav);
    final reason =
        reviewProvider == 'dragonfly' &&
            (!_dragonflyEnabled || !_dragonflyConsent || !_cloudConfigured)
        ? 'Dragonfly is a private test option. Recording uploads are not enabled. Choose another provider in Settings.'
        : n.speechJobCanceled
        ? 'Remaining transcription was canceled. Completed sections and original audio are kept.'
        : n.speechProgress.isNotEmpty
        ? 'This speech job is paused. Connect its original cloud service to resume; completed sections and original audio are kept.'
        : isWav
        ? 'Transcription is off. Open Settings to choose a provider.'
        : 'Only WAV recordings can be transcribed on-device. Older m4a notes can be shared out instead.';
    await Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => ReviewScreen(
          note: n,
          onDraftNotes: _cloudConfigured
              ? (text) => requestNotesDraft(_cloudEndpoint, _cloudToken, text)
              : null,
          speechUpdates: _rev,
          canTranscribe: canTranscribe,
          transcribeUnavailableReason: reason,
          onTranscribe: canTranscribe ? () => _transcribeNote(n) : null,
          onPauseSpeech:
              n.speechJobProvider == 'gemini' || _providerId == 'gemini'
              ? () => _pauseSpeech(n)
              : null,
          onCancelSpeech:
              n.speechJobProvider == 'gemini' || _providerId == 'gemini'
              ? () => _cancelSpeech(n)
              : null,
          onShareAudio: () => _shareNote(n),
          onExport: () => _chooseExport([n]),
          onDelete: () => _deleteNote(n),
          onSaveCopyAudio: () => _saveCopyNote(n),
          onSetReminder: (when) => _setNoteReminder(n, when),
          onClearReminder: () => _clearNoteReminder(n),
          onAddToCalendar: () => _addNoteToCalendar(n),
          // Tests drive the app with debug notes; playback stays off the
          // platform audio channel there.
          debugDisablePlayback: widget.debugNotes != null,
          onSaved: () async {
            try {
              await _store.save(_notes);
            } catch (_) {
              _snack('Could not save the changes.');
              rethrow;
            }
            if (mounted) setState(() {});
          },
        ),
      ),
    );
    if (mounted) setState(() {});
  }

  Future<void> _exportNotes() => _chooseExport(List.of(_notes));

  Future<void> _chooseExport(List<Note> notes) async {
    if (notes.isEmpty) {
      _snack('There are no notes to export.');
      return;
    }
    final format = await showModalBottomSheet<NoteExportFormat>(
      context: context,
      isScrollControlled: true,
      builder: (sheet) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              title: Text(
                'Export ${notes.length == 1 ? "this note" : "all ${notes.length} notes"}',
              ),
              subtitle: const Text(
                'Choose a format. Sharing opens your phone’s chooser; choose WhatsApp to send as a document.',
              ),
            ),
            for (final f in NoteExportFormat.values)
              ListTile(
                title: Text(exportLabel(f)),
                onTap: () => Navigator.pop(sheet, f),
              ),
          ],
        ),
      ),
    );
    if (format == null || !mounted) return;
    final save = await showDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: Text(exportLabel(format)),
        content: Text(
          format == NoteExportFormat.audio && notes.length > 1
              ? 'Share the original recordings together. To save all recordings as one file, choose Restorable backup.'
              : '${format == NoteExportFormat.backup
                    ? "Includes original audio, saved photo copies, all transcript history and saved location."
                    : format == NoteExportFormat.audio
                    ? "Original audio only. Photos and saved location are not included."
                    : format == NoteExportFormat.txt
                    ? "Includes text and saved location; photo files are not included in plain text."
                    : "Includes text, saved location and attached photo copies."} Share only with people you choose. Save to a location you choose, or use your phone’s share chooser.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialog),
            child: const Text('Cancel'),
          ),
          if (!(format == NoteExportFormat.audio && notes.length > 1))
            TextButton(
              onPressed: () => Navigator.pop(dialog, true),
              child: const Text('Save file'),
            ),
          FilledButton(
            onPressed: () => Navigator.pop(dialog, false),
            child: const Text('Share'),
          ),
        ],
      ),
    );
    if (save == null) return;
    var stage = 'create';
    try {
      final files = await createNoteExport(
        notes,
        format,
        await getTemporaryDirectory(),
      );
      if (save) {
        stage = 'save';
        final f = files.single;
        final ext = f.path.split('.').last;
        final path = await FilePicker.platform.saveFile(
          dialogTitle: 'Save ${exportLabel(format)}',
          fileName: f.uri.pathSegments.last,
          type: FileType.custom,
          allowedExtensions: [ext],
          bytes: await f.readAsBytes(),
        );
        if (path != null) _snack('Export saved.');
      } else {
        stage = 'share';
        await Share.shareXFiles(
          files
              .map(
                (f) => XFile(
                  f.path,
                  mimeType: format == NoteExportFormat.audio
                      ? (f.path.endsWith('.m4a') ? 'audio/mp4' : 'audio/wav')
                      : exportMime(format),
                ),
              )
              .toList(),
          text: 'Field Notes - ${notes.length} note(s)',
        );
      }
    } catch (e) {
      _snack(
        e is StateError
            ? e.message.toString()
            : 'Could not $stage ${format.name.toUpperCase()}. Your notes are unchanged. ${stage == "share"
                  ? "Try Export > Save file, then attach the saved document in WhatsApp."
                  : stage == "save"
                  ? "Try Export > Share, or choose another folder."
                  : "Try text export; report the format and this step if it repeats."}',
      );
    }
  }

  Future<bool> _deleteNote(Note n) async {
    final yes = await showDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: const Text('Delete this note?'),
        content: const Text(
          'The note and its recording move to Recently deleted. Pending transcription stops on this phone. You can restore it or permanently delete the audio there. An upload already sent cannot be unsent.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialog, false),
            child: const Text('Keep note'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialog, true),
            child: const Text('Delete note'),
          ),
        ],
      ),
    );
    if (yes != true) return false;
    // Invalidate an in-flight result immediately, before any disk await.
    _noteGeneration[n.id] = (_noteGeneration[n.id] ?? 0) + 1;
    _cancelPendingRetry(n.id);
    final newTrash = [..._trash.where((x) => x.id != n.id), n];
    final newNotes = _notes.where((x) => x.id != n.id).toList();
    try {
      // Journal first: after a crash a duplicate is hidden by _initNotes.
      await _trashStore.save(newTrash);
    } catch (_) {
      _snack('Could not delete the note. It has not been permanently removed.');
      return false;
    }
    // The trash journal is authoritative on restart even if this cleanup fails.
    try {
      await _store.save(newNotes);
    } catch (_) {}
    await _setCloudState(n.id, null);
    if (!mounted) return true;
    setState(() {
      _notes = newNotes;
      _trash = newTrash;
    });
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: const Text('Note moved to Recently deleted.'),
        action: SnackBarAction(label: 'Undo', onPressed: () => _restoreNote(n)),
      ),
    );
    return true;
  }

  Future<void> _restoreNote(Note n) async {
    try {
      final restored = [..._notes.where((x) => x.id != n.id), n]
        ..sort((a, b) => b.createdAt.compareTo(a.createdAt));
      final trash = _trash.where((x) => x.id != n.id).toList();
      await _store.save(restored);
      await _trashStore.save(trash);
      if (mounted)
        setState(() {
          _notes = restored;
          _trash = trash;
        });
      _snack('Note restored. Transcription will not restart until you ask.');
    } catch (_) {
      _snack('Could not restore. The note remains in Recently deleted.');
    }
  }

  Future<void> _permanentlyDelete(Note n) async {
    final yes = await showDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: const Text('Permanently delete recording and note?'),
        content: const Text(
          'This removes the original audio, saved photo copies, location and this note from this phone. It cannot be undone. Copies you exported or shared are not removed.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialog, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialog, true),
            child: const Text('Delete permanently'),
          ),
        ],
      ),
    );
    if (yes != true) return;
    try {
      final others = [..._notes, ..._trash.where((x) => x.id != n.id)];
      if (n.audioPath.isNotEmpty &&
          !others.any((x) => x.audioPath == n.audioPath)) {
        final docs =
            await (widget.debugDirectory ??
                    await getApplicationDocumentsDirectory())
                .resolveSymbolicLinks();
        final audio = File(n.audioPath);
        // Never delete an arbitrary imported/external path or a symlink target.
        if (await audio.exists()) {
          final actual = await audio.resolveSymbolicLinks();
          if (!actual.startsWith('$docs/') ||
              await FileSystemEntity.type(audio.path, followLinks: false) !=
                  FileSystemEntityType.file)
            throw StateError('External recording cannot be removed');
          await audio.delete();
        }
        await discardLocalProgress(
          n.audioPath,
          Directory('$docs/local-transcription-progress'),
        );
      }
      await discardSpeakerProgress(
        n.audioPath,
        Directory(
          '${(widget.debugDirectory == null ? await getApplicationDocumentsDirectory() : await widget.debugDirectory)!.path}/speaker-progress',
        ),
      );
      final media = NoteMediaStore(
        directory: widget.debugDirectory == null
            ? null
            : await widget.debugDirectory,
      );
      for (final photo in n.photos) {
        if (!others.any(
          (other) => other.photos.any((p) => p.path == photo.path),
        ))
          await media.deleteOwned(photo);
      }
      final trash = _trash.where((x) => x.id != n.id).toList();
      await _trashStore.save(trash);
      if (mounted) setState(() => _trash = trash);
      _snack('Deleted permanently from this phone.');
    } catch (_) {
      _snack('Deletion did not finish. Check Recently deleted and try again.');
    }
  }

  void _openTrash() {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (sheet) => StatefulBuilder(
        builder: (ctx, update) => SafeArea(
          child: SizedBox(
            height: MediaQuery.of(ctx).size.height * .7,
            child: Column(
              children: [
                const ListTile(
                  title: Text('Recently deleted'),
                  subtitle: Text(
                    'Audio is kept until you delete it permanently.',
                  ),
                ),
                Expanded(
                  child: _trash.isEmpty
                      ? const Center(child: Text('No deleted notes.'))
                      : ListView(
                          children: [
                            for (final n in _trash)
                              ListTile(
                                title: Text(
                                  '${n.type} - ${DateFormat('d MMM h:mm a').format(n.createdAt)}',
                                ),
                                subtitle: Text('${n.durationSec} seconds'),
                                trailing: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    IconButton(
                                      tooltip: 'Restore note',
                                      icon: const Icon(Icons.restore),
                                      onPressed: () async {
                                        await _restoreNote(n);
                                        if (ctx.mounted) update(() {});
                                      },
                                    ),
                                    IconButton(
                                      tooltip: 'Delete permanently',
                                      icon: const Icon(Icons.delete_forever),
                                      onPressed: () async {
                                        await _permanentlyDelete(n);
                                        if (ctx.mounted) update(() {});
                                      },
                                    ),
                                  ],
                                ),
                              ),
                          ],
                        ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _importNotes() async {
    try {
      final picked = await FilePicker.platform.pickFiles(
        type: FileType.custom,
        allowedExtensions: ['zip'],
      );
      final path = picked?.files.single.path;
      if (path == null) return;
      final docs = await getApplicationDocumentsDirectory();
      final (imported, result) = await importNotes(
        File(path),
        docs,
        _notes.map((n) => n.id).toSet(),
      );
      if (!result.ok) {
        _snack(result.error!);
        return;
      }
      if (imported.isNotEmpty) {
        setState(() {
          _notes.addAll(imported);
          _notes.sort((a, b) => b.createdAt.compareTo(a.createdAt));
        });
        try {
          await _store.save(_notes);
        } catch (_) {
          _snack('Imported, but saving the note list failed.');
        }
      }
      _snack(
        'Import done: ${result.imported} new, ${result.skippedExisting} already here${result.missingAudio > 0 ? ', ${result.missingAudio} without audio' : ''}${result.skippedMalformed > 0 ? ', ${result.skippedMalformed} unreadable entries skipped' : ''}.',
      );
    } catch (_) {
      _snack('Import failed. Nothing was changed.');
    }
  }

  @visibleForTesting
  void debugConfigureCloud({
    required String endpoint,
    required String token,
    Map<String, String>? states,
    String language = 'auto',
  }) {
    _speechLanguage = language;
    _providerId = 'cloud';
    _cloudEndpoint = endpoint;
    _cloudToken = token;
    if (states != null) _cloudStates = Map.of(states);
  }

  @visibleForTesting
  Map<String, String> get cloudStatesDebug => _cloudStates;

  @visibleForTesting
  Future<void> debugTranscribe(Note n) => _transcribeNote(n);

  /// Retries every note still waiting on cloud transcription. Called on app
  /// start; each queued note id must still exist in the note list, and the
  /// queue keeps entries that fail again so nothing is silently dropped.
  Future<void> retryCloudQueue() async {
    if (!_cloudConfigured || _cloudStates.isEmpty) return;
    for (final id in List.of(_cloudStates.keys)) {
      final n = _notes.where((x) => x.id == id).firstOrNull;
      if (n == null) {
        // Note was deleted since - drop its queue entry too.
        await _setCloudState(id, null);
        continue;
      }
      if ((n.speechJobProvider == 'gemini' ||
              n.speechJobProvider == 'dragonfly') &&
          _cloudStates[id] != 'pending')
        continue;
      await _transcribeNote(n, silent: true);
    }
  }

  Future<void> _setCloudState(String noteId, String? state) async {
    if (state == null) {
      _cloudStates.remove(noteId);
    } else {
      _cloudStates[noteId] = state;
    }
    if (mounted) {
      setState(() {});
      _rev.value++;
    }
    try {
      await _queue?.save(_cloudStates);
    } catch (_) {
      _snack(
        'Transcription state kept for this session, but saving it failed.',
      );
    }
  }

  Future<void> _pauseSpeech(Note n) async {
    _speechPauseGeneration[n.id] = (_speechPauseGeneration[n.id] ?? 0) + 1;
    _cancelPendingRetry(n.id);
    n.speechProgress = 'Transcription paused by you. Completed sections and original audio are kept. Tap Transcribe now to resume.';
    await _setCloudState(n.id, 'paused-by-user');
    await _store.save(_notes);
  }

  Future<void> _cancelSpeech(Note n) async {
    if (_activeTranscriptions.contains(n.id)) {
      await _pauseSpeech(n);
      _snack(
        'The current section can still finish. Remaining work is paused. Cancel after it finishes.',
      );
      return;
    }
    final yes = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Cancel remaining transcription?'),
        content: const Text(
          'Unsent sections will not be processed. Completed sections, earlier notes and original audio stay on this phone.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Keep job'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Cancel remaining'),
          ),
        ],
      ),
    );
    if (yes != true) return;
    if (_activeTranscriptions.contains(n.id)) {
      await _pauseSpeech(n);
      _snack(
        'The current section is finishing. Remaining work is paused; cancel after it finishes.',
      );
      return;
    }
    try {
      final dir =
          widget.debugDirectory ?? await getApplicationDocumentsDirectory();
      await GeminiTranscriptionProvider.cancelRemaining(dir, n.id);
      _cancelPendingRetry(n.id);
      n.speechJobCanceled = true;
      n.speechProgress = 'Remaining transcription canceled. Completed sections and original audio are kept.';
      await _setCloudState(n.id, null);
      await _store.save(_notes);
    } catch (_) {
      _snack('Could not save cancellation. Pause the job and try again.');
    }
  }

  @visibleForTesting
  Future<void> debugPauseSpeech(Note n) => _pauseSpeech(n);
  @visibleForTesting
  Future<void> debugSelectProvider(String id) => _setProvider(id);
  @visibleForTesting
  Future<bool> debugRevokeDragonfly() => _revokeDragonfly();
  @visibleForTesting
  Future<TranscriptResult> debugCheckDragonfly(Note n) =>
      _transcribeNote(n, silent: true);
  @visibleForTesting
  void debugConfigureDragonfly({
    required String endpoint,
    required String token,
    bool consent = true,
    String scope = 'test-scope',
    String language = 'auto',
  }) {
    debugConfigureCloud(endpoint: endpoint, token: token);
    _providerId = 'dragonfly';
    _speechLanguage = language;
    _dragonflyConsent = consent;
    _dragonflyScope = scope;
  }

  @visibleForTesting
  void debugConfigureGemini({
    required String endpoint,
    required String token,
    bool consent = true,
  }) {
    debugConfigureCloud(endpoint: endpoint, token: token);
    _providerId = 'gemini';
    _geminiConsent = consent;
  }

  Future<TranscriptResult> _transcribeNote(
    Note n, {
    bool silent = false,
  }) async {
    if (n.speechJobCanceled)
      return const TranscriptResult(
        status: TranscriptionStatus.failed,
        providerId: 'gemini',
        error: 'Remaining transcription was canceled. Completed text and original audio are kept.',
      );
    if (_activeTranscriptions.contains(n.id)) {
      return TranscriptResult(
        status: TranscriptionStatus.pending,
        providerId: _providerId,
      );
    }
    if ((_providerId == 'cloud' || _providerId == 'gemini') && !silent) {
      // Android 13+ asks once; the app fully works without the grant.
      try {
        await AppPermissions.requestOnce(Permission.notification);
      } catch (_) {}
    }
    if (_cloudStates[n.id] == 'pending' && !silent) {
      _snack('Already sent for transcription - waiting for the result.');
      return const TranscriptResult(
        status: TranscriptionStatus.pending,
        providerId: 'cloud',
      );
    }
    final generation = _noteGeneration[n.id] ?? 0;
    final accessGeneration = _cloudAccessGeneration;
    final pauseGeneration = _speechPauseGeneration[n.id] ?? 0;
    _activeTranscriptions.add(n.id);
    setState(() => _transcribingNoteId = n.id);
    var provider = _provider;
    // A queued legacy Cloudflare run never migrates to Gemini on a default change.
    final queued =
        _cloudStates.containsKey(n.id) ||
        ((n.speechJobProvider == 'gemini' ||
                n.speechJobProvider == 'dragonfly') &&
            n.speechProgress.isNotEmpty);
    final route = queued
        ? (n.speechJobProvider.isEmpty ? 'cloud' : n.speechJobProvider)
        : _providerId;
    if (provider is LocalWhisperProvider &&
        route != 'dragonfly' &&
        route != 'gemini' &&
        route != 'cloud') {
      n.speechJobProvider = provider.model.id;
      provider = LocalWhisperProvider(
        manager: provider.manager,
        model: provider.model,
        language: provider.language,
        accessStillAllowed: () =>
            mounted &&
            (_noteGeneration[n.id] ?? 0) == generation &&
            _notes.any((x) => x.id == n.id),
        onProgress: (message) {
          if (mounted) {
            setState(() => n.speechProgress = message);
            _rev.value++;
          }
        },
      );
    }
    if (route == 'dragonfly') {
      if (!_dragonflyEnabled || !_dragonflyConsent || !_cloudConfigured) {
        _activeTranscriptions.remove(n.id);
        setState(() => _transcribingNoteId = null);
        return const TranscriptResult(
          status: TranscriptionStatus.failed,
          providerId: 'dragonfly',
          error: 'Dragonfly uploads are not enabled or separate consent is missing. No audio sent.',
        );
      }
      final docs =
          widget.debugDirectory ?? await getApplicationDocumentsDirectory();
      provider = DragonflyTranscriptionProvider(
        enabled: _dragonflyEnabled,
        consentAccepted: _dragonflyConsent,
        bindingScope: _dragonflyScope,
        endpoint: _cloudEndpoint,
        token: _cloudToken,
        noteId: n.id,
        directory: docs,
        language: _speechLanguage,
        accessStillAllowed: () =>
            mounted &&
            _dragonflyConsent &&
            _cloudAccessGeneration == accessGeneration,
        onProgress: (message) {
          if (mounted && _cloudAccessGeneration == accessGeneration) {
            setState(() => n.speechProgress = message);
            _rev.value++;
          }
        },
      );
      n.speechJobProvider = 'dragonfly';
      try {
        await _store.save(_notes);
        await _setCloudState(n.id, 'pending');
      } catch (_) {
        _activeTranscriptions.remove(n.id);
        setState(() => _transcribingNoteId = null);
        return const TranscriptResult(
          status: TranscriptionStatus.failed,
          providerId: 'dragonfly',
          error: 'Could not save the speech job. No audio sent.',
        );
      }
    } else if (route == 'gemini') {
      if (!_geminiConsent || !_cloudConfigured) {
        _activeTranscriptions.remove(n.id);
        setState(() => _transcribingNoteId = null);
        return const TranscriptResult(
          status: TranscriptionStatus.failed,
          providerId: 'gemini',
          error: 'Connect cloud access and agree to the Gemini notice in Settings first.',
        );
      }
      final docs =
          widget.debugDirectory ?? await getApplicationDocumentsDirectory();
      provider = GeminiTranscriptionProvider(
        endpoint: _cloudEndpoint,
        token: _cloudToken,
        noteId: n.id,
        directory: docs,
        language: _speechLanguage,
        deliberateNewRun: !queued && !silent,
      );
      n.speechJobProvider = 'gemini';
      try {
        await _store.save(_notes);
        await _setCloudState(n.id, 'pending');
      } catch (_) {
        _activeTranscriptions.remove(n.id);
        setState(() => _transcribingNoteId = null);
        return const TranscriptResult(
          status: TranscriptionStatus.failed,
          providerId: 'gemini',
          error: 'Could not save the speech job. No audio sent.',
        );
      }
    } else if (queued && route == 'cloud') {
      provider = CloudTranscriptionProvider(
        endpoint: _cloudEndpoint,
        token: _cloudToken,
        language: n.speechRequestLanguage,
      );
    }
    TranscriptResult result;
    try {
      if (provider is CloudTranscriptionProvider) {
        n.speechJobProvider = 'cloud';
        final queued = _cloudStates.containsKey(n.id);
        if (!silent &&
            (!queued ||
                (n.speechRequestId.isNotEmpty &&
                    n.speechRequestLanguage != _speechLanguage))) {
          n.startSpeechRequest(_speechLanguage);
        }
        // Both new runs and retries need a durable key before audio leaves.
        // A failed earlier save must not become an untrackable retry.
        await _store.save(_notes);
        provider = CloudTranscriptionProvider(
          endpoint: _cloudEndpoint,
          token: _cloudToken,
          language: n.speechRequestId.isEmpty
              ? 'auto' // Legacy queued uploads were always Auto.
              : n.speechRequestLanguage,
        )..noteId = n.speechRequestId.isEmpty ? n.id : n.speechRequestId;
        await _setCloudState(n.id, 'pending');
      }
      result = await provider.transcribe(n.audioPath);
    } catch (_) {
      result = TranscriptResult(
        status: TranscriptionStatus.failed,
        providerId: provider.id,
        error: 'Transcription failed. Your recording was not deleted.',
      );
    } finally {
      _activeTranscriptions.remove(n.id);
    }
    if (!mounted) return result;
    setState(() => _transcribingNoteId = null);
    if ((_noteGeneration[n.id] ?? 0) != generation ||
        !_notes.any((x) => x.id == n.id)) {
      await _setCloudState(n.id, null);
      return const TranscriptResult(
        status: TranscriptionStatus.failed,
        providerId: 'none',
        error: 'Note deleted; result not applied.',
      );
    }
    if (provider.id == 'dragonfly' &&
        _cloudAccessGeneration != accessGeneration) {
      _cancelPendingRetry(n.id);
      await _setCloudState(
        n.id,
        "Dragonfly access changed. Previous connection's jobs are not reused.",
      );
      return const TranscriptResult(
        status: TranscriptionStatus.failed,
        providerId: 'dragonfly',
        error: 'Dragonfly access changed. Result not applied. Audio already sent cannot be recalled.',
      );
    }
    if (provider.id == 'gemini' &&
        (_speechPauseGeneration[n.id] ?? 0) != pauseGeneration &&
        result.status != TranscriptionStatus.done) {
      if (result.text.isNotEmpty) n.speechPartialTranscript = result.text;
      await _setCloudState(n.id, 'paused-by-user');
      await _store.save(_notes);
      return TranscriptResult(
        status: TranscriptionStatus.failed,
        providerId: 'gemini',
        error: n.speechProgress,
        text: n.speechPartialTranscript,
      );
    }
    if (result.status == TranscriptionStatus.done) {
      n.speechProgress = '';
      n.speechPartialTranscript = '';
      setState(() {
        n.applySpeechResult(
          text: result.text,
          engine: result.engine,
          provider: result.providerId,
          language: result.requestedLanguage,
          speakers:
              result.speakersSeparated ?? (provider.isLocalOnly ? false : null),
          timing: result.timedTranscript,
        );
      });
      _cancelPendingRetry(n.id);
      try {
        await _store.save(_notes);
        await _setCloudState(n.id, null);
      } catch (_) {
        _snack('Transcript shown, but saving it failed.');
      }
      if (silent) {
        // A background retry finished while nobody was watching: say so.
        final title =
            'Field visit - ${DateFormat('d MMM, h:mm a').format(n.createdAt)}';
        _notifications.notifyTranscriptReady(title);
      }
    } else if (result.status == TranscriptionStatus.pending) {
      n.speechProgress = result.error ?? 'Transcription in progress';
      if (result.text.isNotEmpty) n.speechPartialTranscript = result.text;
      await _store.save(_notes);
      await _setCloudState(n.id, 'pending');
      // A 202 means the Worker already has (or is finishing) this note:
      // poll for the stored result instead of waiting for the next launch.
      _schedulePendingRetry(
        n,
        seconds: (provider.id == 'gemini' || provider.id == 'dragonfly')
            ? result.retryAfterSeconds
            : null,
      );
      if (!silent) {
        _snack('Sent for transcription - the note updates when it is ready.');
      }
    } else if (provider.id == 'cloud' ||
        provider.id == 'gemini' ||
        provider.id == 'dragonfly') {
      n.speechProgress = result.error ?? 'Transcription paused';
      if (result.text.isNotEmpty) n.speechPartialTranscript = result.text;
      await _store.save(_notes);
      // Cloud failures stay queued and retry on the next app start; the
      // failure path deletes nothing. The note shows the honest state.
      await _setCloudState(n.id, result.error ?? 'failed');
      if (silent) {
        // A background attempt failed while nobody was watching: surface
        // it, with the safety guarantee in the same breath.
        final title =
            'Field visit - ${DateFormat('d MMM, h:mm a').format(n.createdAt)}';
        _notifications.notifyTranscriptionFailed(title);
      }
      if (!silent) {
        _snack(result.error ?? 'Transcription failed.');
      }
    } else {
      n.speechProgress =
          result.error ??
          'Local transcription incomplete. Original audio is kept.';
      await _store.save(_notes);
      _snack(result.error ?? 'Transcription failed.');
    }
    return result;
  }

  Future<void> _downloadModel(WhisperModel model) async {
    setState(() {
      _downloadingModelId = model.id;
      _downloadProgress = 0;
    });
    try {
      await _modelManager.download(
        model,
        onProgress: (p) {
          if (mounted) setState(() => _downloadProgress = p);
        },
      );
      final installed = await _modelManager.isInstalled(model);
      setState(() {
        _downloadingModelId = null;
        _downloadProgress = null;
        _modelInstalled[model.id] = installed;
      });
      _snack(
        installed
            ? 'Model downloaded. Transcription is ready.'
            : 'Download finished but the model looks incomplete. Try again.',
      );
    } catch (_) {
      setState(() {
        _downloadingModelId = null;
        _downloadProgress = null;
      });
      _snack('Model download failed. Check the connection and try again.');
    }
  }

  Future<void> _setProvider(String id) async {
    if (id == 'dragonfly') {
      if (!_dragonflyEnabled || !_cloudConfigured) {
        _snack(
          'Dragonfly recording uploads are not enabled. Existing providers are unchanged.',
        );
        return;
      }
      if (!_dragonflyConsent) {
        final generation = _cloudAccessGeneration;
        final accepted = await showDialog<bool>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: const Text('Use Dragonfly?'),
            content: const SingleChildScrollView(
              child: Text(dragonflyConsentNotice),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text('Not now'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(ctx, true),
                child: const Text('I agree for my recordings'),
              ),
            ],
          ),
        );
        if (accepted != true ||
            !mounted ||
            generation != _cloudAccessGeneration)
          return;
        try {
          final response = await DragonflyTranscriptionProvider(
            enabled: _dragonflyEnabled,
            consentAccepted: true,
            endpoint: _cloudEndpoint,
            token: _cloudToken,
            accessStillAllowed: () => generation == _cloudAccessGeneration,
          ).request('consent', {}, null);
          if (generation != _cloudAccessGeneration ||
              response['status'] != 'accepted')
            throw StateError('Consent unavailable');
          await _settings.save({
            'dragonflyConsent': dragonflyConsentVersion,
            'dragonflyAccount': dragonflyAccountBinding(
              _cloudEndpoint,
              _cloudToken,
              _dragonflyScope,
            ),
          });
          _dragonflyConsent = true;
        } catch (_) {
          _snack('Could not save Dragonfly consent. No audio sent.');
          return;
        }
      }
    }
    if (id == 'gemini') {
      if (!_cloudConfigured) {
        _snack('Connect family cloud access first.');
        return;
      }
      if (!_geminiConsent) {
        final agreed = await showDialog<bool>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: const Text('Use Gemini?'),
            content: const SingleChildScrollView(
              child: Text(
                'Audio goes through the private Cloudflare service to Google Gemini. On the free tier Google may use your audio and text to improve products, and human reviewers may review it. Do not submit sensitive, confidential or personal information, including identifiable farmer interviews.\n\nYou must be 18+ and using this for professional or business purposes with adult users. Agree only for yourself, not other family users.\n\nLong recordings process in sections with visible progress. Shared free quotas can pause work; audio stays on this phone. No paid billing, summaries or automatic provider fallback. Stopping a recording does not upload it. Only tap Transcribe now for permitted recordings.',
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text('Not now'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(ctx, true),
                child: const Text('I agree for my recordings'),
              ),
            ],
          ),
        );
        if (agreed != true || !mounted) return;
        try {
          final response = await GeminiTranscriptionProvider.request(
            endpoint: _cloudEndpoint,
            token: _cloudToken,
            path: 'consent',
          );
          if (response['status'] != 'accepted')
            throw StateError('Consent not accepted');
          await _settings.save({'geminiConsent': geminiConsentVersion});
          _geminiConsent = true;
        } catch (_) {
          _snack('Could not save Gemini consent. No audio was sent.');
          return;
        }
      }
    }
    setState(() => _providerId = id);
    try {
      await _settings.save({
        'provider': id,
        'dragonflyConsent': _dragonflyConsent ? dragonflyConsentVersion : '',
        'dragonflyAccount': _dragonflyConsent
            ? dragonflyAccountBinding(
                _cloudEndpoint,
                _cloudToken,
                _dragonflyScope,
              )
            : '',
        'cloudConsent': _cloudConsent.toString(),
        'geminiConsent': _geminiConsent ? geminiConsentVersion : '',
        'deviceConnection': _managedConnection.toString(),
      });
    } catch (_) {
      _snack('Preference kept for this session, but saving it failed.');
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed &&
        _cloudConsent &&
        (_managedConnection || !_cloudConfigured))
      _checkDeviceConnection();
  }

  Future<void> _connectDevice({String? selectedIdToken}) async {
    if (_connectionBusy) return;
    final result = await showDialog<String>(
      context: context,
      builder: (_) => const _ConnectDeviceDialog(),
    );
    if (result == null || !mounted) return;
    final name = result.trim();
    // Identity first: the family list is checked by the service from a Google
    // sign-in proof. Nothing is saved or sent if sign-in does not complete.
    String? idToken = selectedIdToken;
    if (GoogleSignInSession.required && idToken == null) {
      setState(() => _connectionBusy = true);
      final identity = await GoogleSignInSession.idToken();
      if (!mounted) return;
      setState(() => _connectionBusy = false);
      if (identity.token == null) {
        _snack(
          identity.error ??
              'Google sign-in did not complete. Nothing was requested.',
        );
        return;
      }
      idToken = identity.token;
    }
    _cloudAccessGeneration++;
    _dragonflyScope = DateTime.now().microsecondsSinceEpoch.toString();
    _dragonflyConsent = false;
    _cloudConsent = true;
    _geminiConsent = false;
    _managedConnection = true;
    try {
      await _settings.save({
        'provider': _providerId,
        'cloudConsent': 'true',
        'geminiConsent': '',
        'dragonflyConsent': '',
        'dragonflyAccount': '',
        'dragonflyScope': _dragonflyScope,
        'deviceConnection': 'true',
      });
    } catch (_) {
      _cloudConsent = false;
      _snack(
        'Could not save your consent on this phone. Nothing was sent. Try again.',
      );
      return;
    }
    await _checkDeviceConnection(
      request: true,
      label: name.isEmpty ? 'Family phone' : name,
      idToken: idToken,
    );
  }

  Future<void> _checkDeviceConnection({
    bool request = false,
    String label = 'Family phone',
    String? idToken,
  }) async {
    if (_connectionBusy || !mounted) return;
    setState(() => _connectionBusy = true);
    try {
      final connection = DeviceConnection();
      final proof = await connection.secret();
      final status = await connection.request(
        kCloudEndpoint,
        request ? 'request' : 'status',
        proof,
        label: label,
        idToken: idToken,
      );
      if (!mounted) return;
      if (status == 'approved') {
        if (_cloudToken.isNotEmpty && _cloudToken != proof) {
          _cloudAccessGeneration++;
          _dragonflyConsent = false;
          await _settings.save({
            'dragonflyConsent': '',
            'dragonflyAccount': '',
          });
        }
        await _tokenStore.save(proof);
        final newlyConnected = !_cloudConfigured;
        setState(() {
          _cloudToken = proof;
          _cloudEndpoint = kCloudEndpoint;
          if (newlyConnected) _providerId = 'cloud';
          _connectionState = 'Connected. This phone is approved.';
        });
        await _settings.save({
          'provider': _providerId,
          'cloudConsent': 'true',
          'deviceConnection': 'true',
        });
        if (newlyConnected)
          _snack(
            'Connected. Existing recordings stay local until you tap Transcribe now.',
          );
      } else {
        if (_managedConnection) {
          await _tokenStore.clear();
          _cloudAccessGeneration++;
          _dragonflyConsent = false;
          _geminiConsent = false;
          await _settings.save({
            'geminiConsent': '',
            'dragonflyConsent': '',
            'dragonflyAccount': '',
          });
          _cloudToken = '';
          _cloudEndpoint = '';
          if (_providerId == 'cloud' ||
              _providerId == 'gemini' ||
              _providerId == 'dragonfly')
            _providerId = 'none';
        }
        setState(
          () => _connectionState = switch (status) {
            'pending' => switch (connection.reason) {
              'not-on-family-list' => 'This Google account is not on the family list yet. The owner can add it. Then tap Connect cloud transcription to sign in again. No audio has been sent.',
              'identity-invalid' => 'Google sign-in could not be verified for this phone. Tap Connect cloud transcription to try again. No audio has been sent.',
              'identity-unavailable' => 'Google sign-in could not be checked right now. Try again later. No audio has been sent.',
              _ => 'Family access is not connected yet. If the owner has added your account, tap Connect cloud transcription to sign in again. No audio has been sent.',
            },
            'rejected' => 'Access was declined. Recordings remain on this phone. Ask the family owner before trying again.',
            'revoked' => 'Access was removed by the owner. Recordings remain on this phone.',
            'capacity' => 'The service is at its device or request limit. The owner can review devices. On-device recording still works.',
            _ => 'This phone has not requested access. Tap Connect cloud transcription.',
          },
        );
      }
    } catch (_) {
      if (mounted)
        setState(
          () => _connectionState = 'Could not check the connection. Nothing was uploaded. Try again when online.',
        );
    } finally {
      if (mounted) setState(() => _connectionBusy = false);
    }
  }

  Future<bool> _revokeDragonfly() async {
    final endpoint = _cloudEndpoint, token = _cloudToken;
    _cloudAccessGeneration++;
    setState(() => _dragonflyConsent = false);
    for (final n in _notes.where((n) => n.speechJobProvider == 'dragonfly')) {
      _cancelPendingRetry(n.id);
      n.speechProgress = 'Dragonfly consent removed. Original audio is kept. Audio already sent cannot be recalled.';
      await _setCloudState(n.id, 'dragonfly-consent-removed');
    }
    bool locallySaved = true;
    try {
      await _store.save(_notes);
      await _settings.save({'dragonflyConsent': '', 'dragonflyAccount': ''});
    } catch (_) {
      locallySaved = false;
    }
    _rev.value++;
    if (endpoint.isEmpty || token.isEmpty) return locallySaved;
    try {
      final result = await DragonflyTranscriptionProvider(
        enabled: true,
        consentAccepted: true,
        endpoint: endpoint,
        token: token,
      ).request('revoke', {}, null);
      if (result['status'] != 'revoked')
        throw StateError('Revocation unconfirmed');
      _snack(
        locallySaved
            ? 'Dragonfly consent removed. Audio already sent cannot be recalled.'
            : 'Server consent removed, but saving this phone preference failed. Try again before leaving this account.',
      );
      return locallySaved;
    } catch (_) {
      _snack(
        'Dragonfly stopped on this phone. Server revocation is not confirmed; try again online. Audio already sent cannot be recalled.',
      );
      return false;
    }
  }

  Future<bool> _unlinkCloud() async {
    if (_dragonflyConsent && !await _revokeDragonfly()) return false;
    // Revoke the server credential before claiming the phone is disconnected.
    if (_managedConnection) {
      try {
        final connection = DeviceConnection();
        await connection.request(
          kCloudEndpoint,
          'disconnect',
          await connection.secret(),
        );
      } catch (_) {
        _snack('Could not disconnect from the service. Try again when online.');
        return false;
      }
    }
    _cloudAccessGeneration++;
    _dragonflyConsent = false;
    for (final timer in _pendingRetryTimers.values) {
      timer.cancel();
    }
    _pendingRetryTimers.clear();
    _cloudConsent = false;
    _geminiConsent = false;
    try {
      await _tokenStore.clear();
    } catch (_) {}
    setState(() {
      _cloudToken = '';
      _cloudEndpoint = '';
      if (_providerId == 'cloud' ||
          _providerId == 'gemini' ||
          _providerId == 'dragonfly')
        _providerId = 'none';
    });
    try {
      await _settings.save({
        'provider': _providerId,
        'dragonflyConsent': _dragonflyConsent ? dragonflyConsentVersion : '',
        'dragonflyAccount': _dragonflyConsent
            ? dragonflyAccountBinding(
                _cloudEndpoint,
                _cloudToken,
                _dragonflyScope,
              )
            : '',
        'cloudConsent': _cloudConsent.toString(),
        'geminiConsent': _geminiConsent ? geminiConsentVersion : '',
        'deviceConnection': _managedConnection.toString(),
      });
    } catch (_) {}
    _snack('This phone is unlinked. Recordings stay on the phone.');
    return true;
  }

  Future<void> _setSpeechLanguage(String language) async {
    if (!['auto', 'te', 'hi', 'en'].contains(language)) return;
    try {
      await _settings.save({'speechLanguage': language});
      setState(() => _speechLanguage = language);
      _rev.value++;
    } catch (_) {
      _snack('Could not save the speech language setting.');
    }
  }

  Future<void> _saveProfile(String name, List<String> languages) async {
    setState(() {
      _profileName = name.trim();
      _profileLanguages = languages;
    });
    try {
      await _settings.save({
        'profileName': _profileName,
        'profileLanguages': _profileLanguages.join(','),
      });
    } catch (_) {
      _snack('Could not save the profile on this phone. Try again.');
    }
  }

  void _snack(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
  }

  // Notes home is the landing tab; the big center button opens Record.
  late int _tab = widget.debugInitialTab ?? 1;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: IndexedStack(
        index: _tab,
        children: [
          RecordPage(
            recording: _recording,
            phase: _recordingGuard.phase,
            elapsedSec: _elapsedSec,
            pocketMode: _pocketMode,
            onRecordTap: _onRecordPressed,
          ),
          NotesPage(
            notes: _notes,
            profileName: _profileName,
            providerId: _providerId,
            transcribingNoteId: _transcribingNoteId,
            cloudStates: _cloudStates,
            onOpenReview: (n) => _openReview(n),
            onShare: (n) => _chooseExport([n]),
            onDelete: (n) => _deleteNote(n),
            onTrash: _openTrash,
            onTranscribe: (n) => _transcribeNote(n),
            onImport: _importNotes,
            onExport: _exportNotes,
          ),
          SettingsPage(
            onOpenAccount: kAppAccountConfigured ? _openAccount : null,
            onGoogleSetup: kGoogleCalendarConfigured ? _openGoogleSetup : null,
            accountEmail: _appAccount.isSignedIn
                ? _appAccount.displayIdentity
                : '',
            accountRestoring:
                widget.debugNotes == null && !_appAccount.initialized,
            googleRestoring: _googleCalendar.restoring,
            googleStatus: _googleCalendar.status,
            profileName: _profileName,
            profileLanguages: _profileLanguages,
            onSaveProfile: _saveProfile,
            providerId: _providerId,
            speechLanguage: _speechLanguage,
            onSetSpeechLanguage: _setSpeechLanguage,
            cloudConfigured: _cloudConfigured,
            onConnectDevice: _connectDevice,
            onCheckConnection: _cloudConsent ? _checkDeviceConnection : null,
            connectionState: _connectionState,
            connectionBusy: _connectionBusy,
            onUnlinkCloud: _unlinkCloud,
            modelInstalled: _modelInstalled,
            downloadingModelId: _downloadingModelId,
            downloadProgress: _downloadProgress,
            onSetProvider: (id) => _setProvider(id),
            onDownloadModel: (m) => _downloadModel(m),
            onOpenTranscription: _openTranscriptionSettings,
            googleConfigured: kGoogleCalendarConfigured,
            googleEmail: _googleCalendar.connectedEmail ?? '',
            onGoogleConnect: _connectGoogleCalendar,
            onGoogleDisconnect: _disconnectGoogleCalendar,
          ),
        ],
      ),
      // Match the record screen's dark surface so the dock doesn't read
      // as a cream strip stitched onto it.
      backgroundColor: _tab == 0 ? const Color(0xFF12291A) : null,
      bottomNavigationBar: _HomeNavBar(
        tab: _tab,
        onSelect: (i) => setState(() => _tab = i),
        recording: _recording,
        busy:
            _recordingGuard.phase == RecordPhase.starting ||
            _recordingGuard.phase == RecordPhase.stopping,
        onRecordToggle: _onRecordPressed,
      ),
    );
  }
}

/// The bottom dock from the approved redesign: Notes and Settings flank a
/// raised center record button. Tab indices match the IndexedStack:
/// 0 = Record, 1 = Notes, 2 = Settings.
class _HomeNavBar extends StatelessWidget {
  const _HomeNavBar({
    required this.tab,
    required this.onSelect,
    required this.recording,
    required this.busy,
    required this.onRecordToggle,
  });

  final int tab;
  final ValueChanged<int> onSelect;

  /// While the Record tab is showing, the center button mirrors the
  /// page's own record/stop button - same action, same state.
  final bool recording;
  final bool busy;
  final VoidCallback onRecordToggle;

  @override
  Widget build(BuildContext context) {
    final onRecordTab = tab == 0;
    final barColor = onRecordTab ? const Color(0xFF1E3D28) : Colors.white;
    final selectedColor = onRecordTab
        ? const Color(0xFFA5D6A7)
        : const Color(0xFF1B5E20);
    final unselectedColor = onRecordTab
        ? const Color(0xFF6E8776)
        : const Color(0xFF9A9480);
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 0, 14, 14),
        child: SizedBox(
          height: 86,
          child: Stack(
            alignment: Alignment.bottomCenter,
            clipBehavior: Clip.none,
            children: [
              Container(
                height: 62,
                decoration: BoxDecoration(
                  color: barColor,
                  borderRadius: BorderRadius.circular(24),
                  boxShadow: [
                    BoxShadow(
                      color: const Color(0xFF1C2420).withValues(alpha: 0.12),
                      blurRadius: 22,
                      offset: const Offset(0, 8),
                    ),
                  ],
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: _NavItem(
                        icon: Icons.description_outlined,
                        selectedIcon: Icons.description,
                        label: 'Notes',
                        selected: tab == 1,
                        selectedColor: selectedColor,
                        unselectedColor: unselectedColor,
                        onTap: () => onSelect(1),
                      ),
                    ),
                    const SizedBox(width: 84), // space under the record button
                    Expanded(
                      child: _NavItem(
                        icon: Icons.settings_outlined,
                        selectedIcon: Icons.settings,
                        label: 'Settings',
                        selected: tab == 2,
                        selectedColor: selectedColor,
                        unselectedColor: unselectedColor,
                        onTap: () => onSelect(2),
                      ),
                    ),
                  ],
                ),
              ),
              Positioned(
                bottom: 18,
                child: GestureDetector(
                  onTap: onRecordTab ? onRecordToggle : () => onSelect(0),
                  child: Container(
                    width: 76,
                    height: 76,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      gradient: LinearGradient(
                        begin: Alignment.topLeft,
                        end: Alignment.bottomRight,
                        colors: recording
                            ? const [Color(0xFFD32F2F), Color(0xFFE53935)]
                            : const [Color(0xFF1B5E20), Color(0xFF2E7D32)],
                      ),
                      border: Border.all(
                        color: onRecordTab
                            ? const Color(0xFF12291A)
                            : const Color(0xFFF6F3EC),
                        width: 5,
                      ),
                      boxShadow: [
                        BoxShadow(
                          color:
                              (recording
                                      ? const Color(0xFFD32F2F)
                                      : const Color(0xFF1B5E20))
                                  .withValues(alpha: 0.4),
                          blurRadius: 20,
                          offset: const Offset(0, 8),
                        ),
                      ],
                    ),
                    child: busy
                        ? const Padding(
                            padding: EdgeInsets.all(22),
                            child: CircularProgressIndicator(
                              strokeWidth: 3,
                              color: Colors.white,
                            ),
                          )
                        : Column(
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: [
                              if (recording)
                                const Icon(
                                  Icons.stop_rounded,
                                  color: Colors.white,
                                  size: 30,
                                )
                              else
                                const Icon(
                                  Icons.mic,
                                  color: Colors.white,
                                  size: 28,
                                ),
                              Text(
                                recording ? 'STOP' : 'RECORD',
                                style: const TextStyle(
                                  fontSize: 9,
                                  fontWeight: FontWeight.w700,
                                  letterSpacing: 0.5,
                                  color: Colors.white,
                                ),
                              ),
                            ],
                          ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _NavItem extends StatelessWidget {
  const _NavItem({
    required this.icon,
    required this.selectedIcon,
    required this.label,
    required this.selected,
    required this.selectedColor,
    required this.unselectedColor,
    required this.onTap,
  });

  final IconData icon;
  final IconData selectedIcon;
  final String label;
  final bool selected;
  final Color selectedColor;
  final Color unselectedColor;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final color = selected ? selectedColor : unselectedColor;
    return InkWell(
      borderRadius: BorderRadius.circular(24),
      onTap: onTap,
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Icon(selected ? selectedIcon : icon, color: color, size: 24),
          Text(
            label,
            style: TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w600,
              color: color,
            ),
          ),
        ],
      ),
    );
  }
}

/// Consent dialog for requesting cloud access. It owns its text controller
/// so the controller lives exactly as long as the dialog's widgets, including
/// the closing animation. Pops with the phone label, or null when declined.
class _ConnectDeviceDialog extends StatefulWidget {
  const _ConnectDeviceDialog();

  @override
  State<_ConnectDeviceDialog> createState() => _ConnectDeviceDialogState();
}

class _ConnectDeviceDialogState extends State<_ConnectDeviceDialog> {
  final TextEditingController _label = TextEditingController(
    text: 'Family phone',
  );

  @override
  void dispose() {
    _label.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Connect cloud transcription?'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              'Sign in with a family-listed Google account. Audio stays on this phone until you tap Transcribe now for a note. Stopping a recording does not upload it. This does not give the app Calendar access.',
            ),
            const SizedBox(height: 8),
            const ExpansionTile(
              tilePadding: EdgeInsets.zero,
              title: Text('What is shared and when'),
              children: [
                Text(
                  'Transcribe now sends that note\'s audio to the private family service on Cloudflare for AI transcription. Automatic summaries are temporarily disabled after inaccurate output. Previously requested unfinished jobs can retry when you reopen the app. Connecting alone sends no audio. Shared free daily limits apply.\n\nThe service checks your Google identity and stores your email, Google account ID, phone label and access status. Google sign-in does not replace this audio-sharing consent. Removing your account from the family list revokes access for later requests.',
                ),
              ],
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _label,
              maxLength: 60,
              decoration: const InputDecoration(
                labelText: 'Phone name',
                hintText: 'e.g. Dad field phone',
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Keep audio on phone'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(context, _label.text),
          child: const Text('Agree and request access'),
        ),
      ],
    );
  }
}
