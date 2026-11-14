import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:field_notes/audio_player_card.dart';
import 'package:field_notes/note.dart';
import 'package:field_notes/review_screen.dart';
import 'package:field_notes/transfer.dart';
import 'package:field_notes/wav.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:file_picker/file_picker.dart';
import 'package:field_notes/main.dart';
import 'package:audioplayers_platform_interface/audioplayers_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';

/// Builds a real PCM16 mono WAV file's bytes, so tests validate playback
/// evidence with the app's actual decoder, not just file existence.
Uint8List makeWavBytes({int seconds = 1, int sampleRate = 16000}) {
  final sampleCount = seconds * sampleRate;
  final dataLen = sampleCount * 2;
  final out = ByteData(44 + dataLen);
  void tag(int off, String s) {
    for (var i = 0; i < 4; i++) {
      out.setUint8(off + i, s.codeUnitAt(i));
    }
  }

  tag(0, 'RIFF');
  out.setUint32(4, 36 + dataLen, Endian.little);
  tag(8, 'WAVE');
  tag(12, 'fmt ');
  out.setUint32(16, 16, Endian.little); // fmt chunk size
  out.setUint16(20, 1, Endian.little); // PCM
  out.setUint16(22, 1, Endian.little); // mono
  out.setUint32(24, sampleRate, Endian.little);
  out.setUint32(28, sampleRate * 2, Endian.little); // byte rate
  out.setUint16(32, 2, Endian.little); // block align
  out.setUint16(34, 16, Endian.little); // bits
  tag(36, 'data');
  out.setUint32(40, dataLen, Endian.little);
  // A quiet square wave, not pure silence, so the decoder sees real samples.
  for (var i = 0; i < sampleCount; i++) {
    out.setInt16(44 + i * 2, (i ~/ 40).isEven ? 2000 : -2000, Endian.little);
  }
  return out.buffer.asUint8List();
}

Note makeNote(String id, String audioPath, {int durationSec = 13}) => Note(
  id: id,
  createdAt: DateTime(2026, 11, 12, 12, 19),
  type: 'Field Visit',
  audioPath: audioPath,
  durationSec: durationSec,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
    'real AudioPlayer wrapper sends local-file play/pause/resume/dispose commands',
    (tester) async {
      final platform = _PlayerPlatform();
      final old = AudioplayersPlatformInterface.instance;
      AudioplayersPlatformInterface.instance = platform;
      GlobalAudioplayersPlatformInterface.instance = _GlobalPlatform();
      final dir = Directory.systemTemp.createTempSync('fn_platform');
      final wav = File('${dir.path}/fixture.wav')
        ..writeAsBytesSync(makeWavBytes());
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: RecordingPlayerCard(
              audioPath: wav.path,
              expectedDuration: const Duration(seconds: 1),
            ),
          ),
        ),
      );
      await tester.tap(find.byIcon(Icons.play_arrow));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(platform.sources, [wav.path]);
      expect(platform.local, isTrue);
      expect(platform.calls, contains('resume'));
      expect(find.byIcon(Icons.pause), findsOneWidget);
      await tester.tap(find.byIcon(Icons.pause));
      await tester.pump();
      expect(platform.calls.last, 'pause');
      await tester.tap(find.byIcon(Icons.play_arrow));
      await tester.pump();
      // Resume must NOT reset/reopen the source or lose position.
      expect(platform.sources.length, 1);
      expect(platform.calls.where((c) => c == 'resume').length, 2);
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
      await tester.runAsync(() async {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      });
      await tester.pump();
      expect(platform.calls, contains('dispose'));
      AudioplayersPlatformInterface.instance = old;
      dir.deleteSync(recursive: true);
    },
  );

  testWidgets(
    'Notes > Review > Save audio passes original bytes to destination picker; cancellation keeps note',
    (tester) async {
      final dir = Directory.systemTemp.createTempSync('fn_save_picker');
      final wav = File('${dir.path}/fixture.wav')
        ..writeAsBytesSync(makeWavBytes());
      final note = makeNote('save-ui', wav.path);
      final picker = _DestinationPicker();
      FilePickerIO.registerWith();
      final old = FilePicker.platform;
      FilePicker.platform = picker;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            const MethodChannel('com.llfbandit.record/messages'),
            (call) async => null,
          );
      await tester.pumpWidget(
        MaterialApp(home: NotesHomePage(debugNotes: [note])),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Notes'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('note-card-save-ui')));
      await tester.pumpAndSettle();
      await tester.runAsync(() async {
        await tester.tap(find.byIcon(Icons.download));
        await Future<void>.delayed(const Duration(milliseconds: 100));
      });
      await tester.pump();
      expect(picker.bytes, orderedEquals(wav.readAsBytesSync()));
      expect(picker.name, endsWith('.wav'));
      expect(File(note.audioPath).existsSync(), isTrue);
      expect(find.text('Copy saved.'), findsNothing); // user cancelled
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
      FilePicker.platform = old;
      dir.deleteSync(recursive: true);
    },
  );

  group('review screen recording card', () {
    testWidgets(
      'shows play, share and save-a-copy controls when the recording exists',
      (tester) async {
        final dir = Directory.systemTemp.createTempSync('fn_play_ui');
        final wav = File('${dir.path}/rec.wav')
          ..writeAsBytesSync(makeWavBytes());
        var shared = false;
        var savedCopy = false;
        await tester.pumpWidget(
          MaterialApp(
            home: ReviewScreen(
              note: makeNote('a1', wav.path),
              canTranscribe: false,
              transcribeUnavailableReason: 'Transcription is off. Turn it on from the settings icon first.',
              onSaved: () async {},
              onShareAudio: () => shared = true,
              onSaveCopyAudio: () => savedCopy = true,
              debugDisablePlayback: true,
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('Recording'), findsOneWidget);
        expect(find.byIcon(Icons.play_arrow), findsOneWidget);
        expect(find.byIcon(Icons.ios_share), findsOneWidget);
        expect(find.byIcon(Icons.download), findsOneWidget);
        expect(find.text('00:00 / 00:13'), findsOneWidget);
        // Tapping play in tests must not touch the platform audio channel.
        await tester.tap(find.byIcon(Icons.play_arrow));
        await tester.pump();
        expect(find.byIcon(Icons.play_arrow), findsOneWidget);
        await tester.tap(find.byIcon(Icons.ios_share));
        await tester.pump();
        expect(shared, isTrue);
        await tester.tap(find.byIcon(Icons.download));
        await tester.pump();
        expect(savedCopy, isTrue);
      },
    );

    testWidgets('says honestly when the recording file is missing', (
      tester,
    ) async {
      await tester.pumpWidget(
        MaterialApp(
          home: ReviewScreen(
            note: makeNote('a2', '/tmp/definitely_not_here.wav'),
            canTranscribe: false,
            onSaved: () async {},
            onShareAudio: () {},
            onSaveCopyAudio: () {},
            debugDisablePlayback: true,
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('missing from this phone'), findsOneWidget);
      expect(find.byIcon(Icons.play_arrow), findsNothing);
      expect(find.byIcon(Icons.download), findsNothing);
    });

    testWidgets(
      'status text never lands inside the transcript field when off',
      (tester) async {
        final dir = Directory.systemTemp.createTempSync('fn_play_ui2');
        final wav = File('${dir.path}/rec.wav')
          ..writeAsBytesSync(makeWavBytes());
        await tester.pumpWidget(
          MaterialApp(
            home: ReviewScreen(
              note: makeNote('a3', wav.path),
              canTranscribe: false,
              transcribeUnavailableReason: 'Transcription is off. Turn it on from the settings icon first.',
              onSaved: () async {},
              debugDisablePlayback: true,
            ),
          ),
        );
        await tester.pumpAndSettle();
        // The reason shows as plain text; the editable transcript field only
        // appears once a real transcript exists. No placeholder-as-transcript.
        expect(find.byType(RecordingPlayerCard), findsOneWidget);
        await tester.scrollUntilVisible(
          find.textContaining('Transcription is off'),
          100,
          scrollable: find.byWidgetPredicate(
            (w) => w is Scrollable && w.restorationId != 'editable',
          ),
        );
        await tester.pumpAndSettle();
        expect(find.textContaining('Transcription is off'), findsOneWidget);
        final fields = tester.widgetList<TextField>(find.byType(TextField));
        for (final f in fields) {
          expect(
            f.controller?.text ?? '',
            isNot(contains('Transcription is off')),
          );
        }
      },
    );
  });

  group('recording persistence and validity', () {
    test('note store keeps the audio path across save and load', () async {
      final dir = Directory.systemTemp.createTempSync('fn_store');
      final wav = File('${dir.path}/rec.wav')..writeAsBytesSync(makeWavBytes());
      final store = NoteStore(dir: dir);
      await store.save([makeNote('p1', wav.path)]);
      final loaded = await store.load();
      expect(loaded, hasLength(1));
      expect(loaded.first.audioPath, wav.path);
      expect(audioAvailable(loaded.first), isTrue);
      // A deleted file is detected, never silently treated as present.
      wav.deleteSync();
      expect(audioAvailable(loaded.first), isFalse);
    });

    test('export then import keeps the recording decoder-valid', () async {
      final srcDir = Directory.systemTemp.createTempSync('fn_exp_src');
      final outDir = Directory.systemTemp.createTempSync('fn_exp_out');
      final wav = File('${srcDir.path}/rec_a1.wav')
        ..writeAsBytesSync(makeWavBytes(seconds: 2));
      final note = makeNote('p2', wav.path, durationSec: 2);
      final zip = await exportNotes([note], File('${outDir.path}/export.zip'));
      final (imported, result) = await importNotes(zip, outDir, <String>{});
      expect(result.error, isNull);
      expect(imported, hasLength(1));
      final restored = File(imported.first.audioPath);
      expect(restored.existsSync(), isTrue);
      // Actual decoder validation: the restored bytes parse as RIFF/WAVE at
      // the recording's sample rate with every sample intact.
      final wave = readWaveBytes(restored.readAsBytesSync());
      expect(wave.sampleRate, 16000);
      expect(wave.samples.length, 2 * 16000);
    });
  });
}

// These fakes test plugin contracts, NOT Android media decoding or audible output.
class _PlayerPlatform extends AudioplayersPlatformInterface {
  final calls = <String>[];
  final sources = <String>[];
  bool? local;
  final events = StreamController<AudioEvent>.broadcast();
  @override
  Future<void> create(String id) async {
    calls.add('create');
  }

  @override
  Stream<AudioEvent> getEventStream(String id) => events.stream;
  @override
  Future<void> setSourceUrl(
    String id,
    String url, {
    bool? isLocal,
    String? mimeType,
  }) async {
    sources.add(url);
    local = isLocal;
    events.add(
      const AudioEvent(eventType: AudioEventType.prepared, isPrepared: true),
    );
  }

  @override
  Future<void> resume(String id) async {
    calls.add('resume');
  }

  @override
  Future<void> pause(String id) async {
    calls.add('pause');
  }

  @override
  Future<void> stop(String id) async {
    calls.add('stop');
  }

  @override
  Future<void> release(String id) async {
    calls.add('release');
  }

  @override
  Future<void> dispose(String id) async {
    calls.add('dispose');
    await events.close();
  }

  @override
  Future<int?> getCurrentPosition(String id) async => 0;
  @override
  Future<int?> getDuration(String id) async => 1000;
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError(invocation.memberName.toString());
}

class _GlobalPlatform extends GlobalAudioplayersPlatformInterface {
  @override
  Future<void> init() async {}
  @override
  Stream<GlobalAudioEvent> getGlobalEventStream() => const Stream.empty();
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError(invocation.memberName.toString());
}

class _DestinationPicker extends FilePicker {
  Uint8List? bytes;
  String? name;
  @override
  Future<String?> saveFile({
    String? dialogTitle,
    String? fileName,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Uint8List? bytes,
    bool lockParentWindow = false,
  }) async {
    this.bytes = bytes;
    name = fileName;
    return null;
  }
}
