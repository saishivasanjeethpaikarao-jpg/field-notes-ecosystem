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
import 'note_export.dart';
import 'device_connection.dart';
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
    @visibleForTesting this.debugDirectory,
    @visibleForTesting this.debugRecording = false,
    @visibleForTesting this.debugPocketMode = true,
  });

  final List<Note>? debugNotes;
  final Directory? debugDirectory;
  final bool debugRecording;
  final bool debugPocketMode;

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
  String _connectionState = '';
  bool _connectionBusy = false;
  bool _cloudConsent = false;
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
    WidgetsBinding.instance.addObserver(this);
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
    final trash = await _trashStore.load();
    notes.removeWhere((n) => trash.any((t) => t.id == n.id));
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

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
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
          onExport: () => _chooseExport([n]),
          onDelete: () => _deleteNote(n),
          onSaveCopyAudio: () => _saveCopyNote(n),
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
              : 'Save to a location you choose, or share through WhatsApp or another app.',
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
    try {
      final files = await createNoteExport(
        notes,
        format,
        await getTemporaryDirectory(),
      );
      if (save) {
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
        e is StateError ? e.message.toString() : 'Could not export this format. Your notes are unchanged. Try another format.',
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
          'This removes the original audio and this note from this phone. It cannot be undone. Copies you exported or shared are not removed.',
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
    final generation = _noteGeneration[n.id] ?? 0;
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
    if ((_noteGeneration[n.id] ?? 0) != generation ||
        !_notes.any((x) => x.id == n.id)) {
      await _setCloudState(n.id, null);
      return const TranscriptResult(
        status: TranscriptionStatus.failed,
        providerId: 'none',
        error: 'Note deleted; result not applied.',
      );
    }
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
      await _settings.save({
        'provider': id,
        'cloudConsent': _cloudConsent.toString(),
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

  Future<void> _connectDevice() async {
    if (_connectionBusy) return;
    final label = TextEditingController(text: 'Family phone');
    final agreed = await showDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: const Text('Connect cloud transcription?'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'Your recordings are sent to the private family service when you ask to transcribe. New recordings use cloud transcription after approval. Existing recordings are not uploaded just by connecting. Shared free daily limits apply; access is not unlimited.\n\nOne owner approval is needed for a new phone. There are no expiring codes to type. Approval stays on this phone across app updates.',
              ),
              const SizedBox(height: 12),
              TextField(
                controller: label,
                maxLength: 60,
                decoration: const InputDecoration(
                  labelText: 'Phone name for owner approval',
                  hintText: 'e.g. Dad field phone',
                ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialog, false),
            child: const Text('Keep audio on phone'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialog, true),
            child: const Text('Agree and request access'),
          ),
        ],
      ),
    );
    final name = label.text.trim();
    label.dispose();
    if (agreed != true) return;
    _cloudConsent = true;
    _managedConnection = true;
    try {
      await _settings.save({
        'provider': _providerId,
        'cloudConsent': 'true',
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
    );
  }

  Future<void> _checkDeviceConnection({
    bool request = false,
    String label = 'Family phone',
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
      );
      if (!mounted) return;
      if (status == 'approved') {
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
        if (_managedConnection &&
            (status == 'revoked' || status == 'rejected')) {
          await _tokenStore.clear();
          _cloudToken = '';
          _cloudEndpoint = '';
          if (_providerId == 'cloud') _providerId = 'none';
        }
        setState(
          () => _connectionState = switch (status) {
            'pending' => 'Waiting for the family owner to approve this phone. Reopen the app or tap Check connection after approval. No audio has been sent.',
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

  Future<void> _unlinkCloud() async {
    _cloudConsent = false;
    try {
      await _tokenStore.clear();
    } catch (_) {}
    setState(() {
      _cloudToken = '';
      _cloudEndpoint = '';
      if (_providerId == 'cloud') _providerId = 'none';
    });
    try {
      await _settings.save({
        'provider': _providerId,
        'cloudConsent': _cloudConsent.toString(),
        'deviceConnection': _managedConnection.toString(),
      });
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
            onShare: (n) => _chooseExport([n]),
            onDelete: (n) => _deleteNote(n),
            onTrash: _openTrash,
            onTranscribe: (n) => _transcribeNote(n),
            onImport: _importNotes,
            onExport: _exportNotes,
          ),
          SettingsPage(
            providerId: _providerId,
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
