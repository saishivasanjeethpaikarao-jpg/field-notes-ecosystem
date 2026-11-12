import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:intl/intl.dart';
import 'package:path_provider/path_provider.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:record/record.dart';
import 'package:share_plus/share_plus.dart';

import 'cloud_transcription.dart';
import 'enrollment.dart';
import 'local_whisper.dart';
import 'notifications.dart';
import 'pages/notes_page.dart';
import 'pages/record_page.dart';
import 'pages/settings_page.dart';
import 'note.dart';
import 'review_screen.dart';
import 'token_store.dart';
import 'transcription.dart';
import 'transfer.dart';
import 'whisper_models.dart';

/// The family's private transcription service. This address is app
/// configuration, not a secret - the per-phone bearer token is issued at
/// enrollment and lives in OS secure storage, never in this file.
const kCloudEndpoint =
    'https://field-notes-transcribe.saishivasanjeethpaikarao.workers.dev';

void main() {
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

  Future<void> save(Map<String, String> settings) async {
    final f = await _file();
    final tmp = File('${f.path}.tmp');
    await tmp.writeAsString(jsonEncode(settings));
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
  /// audio, otherwise null. Always clears the marker.
  Future<Note?> recover() async {
    try {
      final f = await _markerFile();
      if (!await f.exists()) return null;
      final j = jsonDecode(await f.readAsString()) as Map<String, dynamic>;
      await clear();
      final audioPath = j['audioPath'] as String? ?? '';
      final audio = File(audioPath);
      if (audioPath.isEmpty || !audio.existsSync() || audio.lengthSync() == 0) {
        return null;
      }
      return Note(
        id: DateTime.now().millisecondsSinceEpoch.toString(),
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
  return ThemeData(
    colorScheme: ColorScheme.fromSeed(seedColor: brand),
    useMaterial3: true,
    fontFamily: fontFamily,
    appBarTheme: AppBarTheme(
      centerTitle: false,
      titleTextStyle: TextStyle(
        color: brand,
        fontSize: 24,
        fontWeight: FontWeight.w600,
        fontFamily: fontFamily,
      ),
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
    @visibleForTesting this.debugRecording = false,
    @visibleForTesting this.debugPocketMode = true,
  });

  final List<Note>? debugNotes;
  final bool debugRecording;
  final bool debugPocketMode;

  @override
  State<NotesHomePage> createState() => _NotesHomePageState();
}

class _NotesHomePageState extends State<NotesHomePage> {
  final AudioRecorder _recorder = AudioRecorder();
  final NoteStore _store = NoteStore();
  final RecordingSession _session = RecordingSession();
  final SettingsStore _settings = SettingsStore();
  final WhisperModelManager _modelManager = WhisperModelManager();
  List<Note> _notes = [];
  bool _recording = false;
  bool _pocketMode = false; // foreground service confirmed running
  int _elapsedSec = 0;
  Timer? _timer;
  DateTime? _startedAt;
  String? _currentPath;

  final _notifications = FieldNotesNotifications();
  final _pendingRetryTimers = <String, Timer>{};

  void _schedulePendingRetry(Note n) {
    if (_pendingRetryTimers.containsKey(n.id)) return;
    _pendingRetryTimers[n.id] = Timer(NotesHomePage.pendingRetryDelay, () {
      _pendingRetryTimers.remove(n.id);
      if (mounted && _cloudStates[n.id] == 'pending') {
        _transcribeNote(n, silent: true);
      }
    });
  }

  void _cancelPendingRetry(String noteId) {
    _pendingRetryTimers.remove(noteId)?.cancel();
  }

  String _providerId = 'none';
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
    if (_providerId == 'cloud') {
      if (_cloudConfigured) {
        return CloudTranscriptionProvider(
          endpoint: _cloudEndpoint,
          token: _cloudToken,
        );
      }
      // Selected but not connected yet: behave like no provider and let the
      // settings page explain, never pretend a transcript can happen.
      return const NoTranscriptionProvider();
    }
    for (final m in whisperModelCatalog) {
      if (_providerId == m.id) {
        return LocalWhisperProvider(manager: _modelManager, model: m);
      }
    }
    return const NoTranscriptionProvider();
  }

  @override
  void initState() {
    super.initState();
    if (widget.debugNotes != null) {
      _notes = widget.debugNotes!;
      _recording = widget.debugRecording;
      _pocketMode = widget.debugPocketMode;
    } else {
      _initNotes();
    }
  }

  Future<void> _initNotes() async {
    await _notifications.init();
    final notes = await _store.load();
    final settings = await _settings.load();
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
      _providerId = settings['provider'] ?? 'none';
      _cloudEndpoint = cloudToken.isNotEmpty ? kCloudEndpoint : '';
      _cloudToken = cloudToken;
      _cloudStates = queued;
      _modelInstalled.addAll(installed);
      if (recovered != null) _notes.insert(0, recovered);
    });
    await retryCloudQueue();
    if (recovered != null) {
      _snack('Recovered a recording from before the app closed.');
      try {
        await _store.save(_notes);
      } catch (_) {
        _snack(
          'Recovered audio is on the phone, but the note list could not be saved.',
        );
      }
    }
  }

  @override
  void dispose() {
    for (final t in _pendingRetryTimers.values) {
      t.cancel();
    }
    _pendingRetryTimers.clear();
    _timer?.cancel();
    _recorder.dispose();
    super.dispose();
  }

  Future<bool> _startForegroundService() async {
    // Keeps the recorder alive when the screen locks or the app is
    // backgrounded (pocket recording). Shows a persistent notification.
    try {
      await FlutterForegroundTask.startService(
        notificationTitle: 'Field Notes is recording',
        notificationText: 'Recording continues while the phone is locked.',
        notificationButtons: const [],
      );
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<void> _startRecording() async {
    final mic = await Permission.microphone.request();
    if (!mic.isGranted) {
      _snack('Microphone permission is needed to record.');
      return;
    }
    final notif = await Permission.notification.request();
    if (!notif.isGranted) {
      // Recording still works; the foreground-service notification just
      // stays hidden on Android 13+. Continue anyway.
    }
    final dir = await getApplicationDocumentsDirectory();
    // WAV 16 kHz mono: playable everywhere and directly transcribable
    // on-device (AAC would need a codec step we do not ship).
    final path = '${dir.path}/rec_${DateTime.now().millisecondsSinceEpoch}.wav';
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
    } catch (_) {
      try {
        await FlutterForegroundTask.stopService();
      } catch (_) {}
      _snack('Recording failed to start. Nothing was captured.');
      return;
    }
    _currentPath = path;
    _startedAt = DateTime.now();
    await _session.mark(path, _startedAt!);
    _elapsedSec = 0;
    _timer = Timer.periodic(const Duration(seconds: 1), (_) {
      setState(() => _elapsedSec++);
    });
    setState(() {
      _recording = true;
      _pocketMode = serviceOk;
    });
    if (!serviceOk) {
      _snack(
        'Background recording is unavailable. Keep the screen on for this one.',
      );
    }
  }

  Future<void> _stopRecording() async {
    _timer?.cancel();
    String? path;
    try {
      path = await _recorder.stop();
    } catch (_) {
      path = null;
    }
    try {
      await FlutterForegroundTask.stopService();
    } catch (_) {}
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

  Future<void> _openReview(Note n) async {
    final isWav = n.audioPath.toLowerCase().endsWith('.wav');
    final canTranscribe = _providerId == 'cloud'
        ? _cloudConfigured
        : _providerId != 'none' && isWav;
    final reason = isWav
        ? 'Transcription is off. Open Settings to choose a provider.'
        : 'Only WAV recordings can be transcribed on-device. Older m4a notes can be shared out instead.';
    await Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => ReviewScreen(
          note: n,
          canTranscribe: canTranscribe,
          transcribeUnavailableReason: reason,
          onTranscribe: canTranscribe ? () => _transcribeNote(n) : null,
          onShareAudio: () => _shareNote(n),
          onSaveCopyAudio: () => _saveCopyNote(n),
          // Tests drive the app with debug notes; playback stays off the
          // platform audio channel there.
          debugDisablePlayback: widget.debugNotes != null,
          onSaved: () async {
            try {
              await _store.save(_notes);
            } catch (_) {
              _snack('Could not save the changes.');
            }
            if (mounted) setState(() {});
          },
        ),
      ),
    );
    if (mounted) setState(() {});
  }

  Future<void> _exportNotes() async {
    if (_notes.isEmpty) {
      _snack('There are no notes to export yet.');
      return;
    }
    try {
      final dir = await getTemporaryDirectory();
      final stamp = DateFormat('yyyyMMdd-HHmm').format(DateTime.now());
      final file = File('${dir.path}/field-notes-export-$stamp.zip');
      await exportNotes(_notes, file);
      await Share.shareXFiles([
        XFile(file.path),
      ], text: 'Field Notes export (${_notes.length} notes)');
    } catch (_) {
      _snack('Export failed. The notes are still safe on this phone.');
    }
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
  }) {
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
      await _transcribeNote(n, silent: true);
    }
  }

  Future<void> _setCloudState(String noteId, String? state) async {
    if (state == null) {
      _cloudStates.remove(noteId);
    } else {
      _cloudStates[noteId] = state;
    }
    if (mounted) setState(() {});
    try {
      await _queue?.save(_cloudStates);
    } catch (_) {
      _snack(
        'Transcription state kept for this session, but saving it failed.',
      );
    }
  }

  Future<TranscriptResult> _transcribeNote(
    Note n, {
    bool silent = false,
  }) async {
    if (_activeTranscriptions.contains(n.id)) {
      return TranscriptResult(
        status: TranscriptionStatus.pending,
        providerId: _providerId,
      );
    }
    if (_providerId == 'cloud' && !silent) {
      // Android 13+ asks once; the app fully works without the grant.
      try {
        await Permission.notification.request();
      } catch (_) {}
    }
    if (_providerId == 'cloud' && _cloudStates[n.id] == 'pending' && !silent) {
      _snack('Already sent for transcription - waiting for the result.');
      return const TranscriptResult(
        status: TranscriptionStatus.pending,
        providerId: 'cloud',
      );
    }
    _activeTranscriptions.add(n.id);
    setState(() => _transcribingNoteId = n.id);
    final provider = _provider;
    if (provider is CloudTranscriptionProvider) {
      provider.noteId = n.id;
      // Persist BEFORE upload, including the very first attempt.
      await _setCloudState(n.id, 'pending');
    }
    TranscriptResult result;
    try {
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
    if (result.status == TranscriptionStatus.done) {
      setState(() {
        n.speakersSeparated =
            result.speakersSeparated ?? (provider.isLocalOnly ? false : null);
        n.transcriptionEngine = result.engine;
        n.originalTranscript = result.text;
        n.transcript = result.text;
        if (result.summary.isNotEmpty) n.summary = result.summary;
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
        final title = n.summary.isNotEmpty
            ? n.summary
            : 'Field visit - ${DateFormat('d MMM, h:mm a').format(n.createdAt)}';
        _notifications.notifyTranscriptReady(title);
      }
    } else if (result.status == TranscriptionStatus.pending) {
      await _setCloudState(n.id, 'pending');
      // A 202 means the Worker already has (or is finishing) this note:
      // poll for the stored result instead of waiting for the next launch.
      _schedulePendingRetry(n);
      if (!silent) {
        _snack('Sent for transcription - the note updates when it is ready.');
      }
    } else if (_providerId == 'cloud') {
      // Cloud failures stay queued and retry on the next app start; the
      // recording is never dropped. The note shows the honest state.
      await _setCloudState(n.id, result.error ?? 'failed');
      if (!silent) {
        _snack(result.error ?? 'Transcription failed.');
      }
    } else {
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
    setState(() => _providerId = id);
    try {
      await _settings.save({'provider': id});
    } catch (_) {
      _snack('Preference kept for this session, but saving it failed.');
    }
  }

  /// Links the private service with a one-time family code. Returns null
  /// on success or a user-readable error for the dialog.
  Future<String?> _linkCloud(String code) async {
    try {
      final token = await EnrollmentService(endpoint: kCloudEndpoint)
          .enroll(code, deviceLabel: 'father phone');
      await _tokenStore.save(token);
      setState(() {
        _cloudToken = token;
        _cloudEndpoint = kCloudEndpoint;
        _providerId = 'cloud';
      });
      try {
        await _settings.save({'provider': 'cloud'});
      } catch (_) {}
      _snack('Private service linked. Cloud transcription is on.');
      return null;
    } on EnrollmentException catch (e) {
      return e.message;
    } catch (_) {
      return 'Could not link right now. Check the connection and try again.';
    }
  }

  Future<void> _unlinkCloud() async {
    try {
      await _tokenStore.clear();
    } catch (_) {}
    setState(() {
      _cloudToken = '';
      _cloudEndpoint = '';
      if (_providerId == 'cloud') _providerId = 'none';
    });
    try {
      await _settings.save({'provider': _providerId});
    } catch (_) {}
    _snack('This phone is unlinked. Recordings stay on the phone.');
  }

  void _snack(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
  }

  int _tab = 0;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: IndexedStack(
        index: _tab,
        children: [
          RecordPage(
            recording: _recording,
            elapsedSec: _elapsedSec,
            pocketMode: _pocketMode,
            onRecordTap: _recording ? _stopRecording : _startRecording,
          ),
          NotesPage(
            notes: _notes,
            providerId: _providerId,
            transcribingNoteId: _transcribingNoteId,
            cloudStates: _cloudStates,
            onOpenReview: (n) => _openReview(n),
            onShare: (n) => _shareNote(n),
            onTranscribe: (n) => _transcribeNote(n),
            onImport: _importNotes,
            onExport: _exportNotes,
          ),
          SettingsPage(
            providerId: _providerId,
            cloudConfigured: _cloudConfigured,
            onLinkCloud: _linkCloud,
            onUnlinkCloud: _unlinkCloud,
            modelInstalled: _modelInstalled,
            downloadingModelId: _downloadingModelId,
            downloadProgress: _downloadProgress,
            onSetProvider: (id) => _setProvider(id),
            onDownloadModel: (m) => _downloadModel(m),
          ),
        ],
      ),
      bottomNavigationBar: NavigationBar(
        selectedIndex: _tab,
        onDestinationSelected: (i) => setState(() => _tab = i),
        destinations: const [
          NavigationDestination(
            icon: Icon(Icons.mic_none),
            selectedIcon: Icon(Icons.mic),
            label: 'Record',
          ),
          NavigationDestination(icon: Icon(Icons.list_alt), label: 'Notes'),
          NavigationDestination(
            icon: Icon(Icons.settings_outlined),
            selectedIcon: Icon(Icons.settings),
            label: 'Settings',
          ),
        ],
      ),
    );
  }
}
