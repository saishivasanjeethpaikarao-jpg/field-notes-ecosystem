import 'dart:io';
import 'dart:math';
import 'dart:ui' as ui;

import 'package:image_picker/image_picker.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:geolocator/geolocator.dart';

import 'note.dart';
import 'place_lookup.dart';
import 'permission_setup.dart';

import 'package:permission_handler/permission_handler.dart' as permissions;

/// Copies picked/camera photos into app-owned storage. Re-encoding strips EXIF,
/// including hidden GPS. Gallery/camera originals are never changed/deleted.
class NoteMediaStore {
  NoteMediaStore({Directory? directory}) : _directory = directory;
  final Directory? _directory;
  static const pendingNoteKey = 'pending-note-photo-v1';
  Future<Directory> _root() async => Directory(
    '${(_directory ?? await getApplicationDocumentsDirectory()).path}/note-photos',
  );
  Future<void> markPending(String id) async {
    await (await SharedPreferences.getInstance()).setString(pendingNoteKey, id);
  }

  Future<void> clearPending() async {
    await (await SharedPreferences.getInstance()).remove(pendingNoteKey);
  }

  Future<NotePhoto> copyPhoto(XFile selected) async {
    if (await selected.length() > 25 * 1024 * 1024)
      throw StateError('Choose a photo smaller than 25 MB.');
    final bytes = await selected.readAsBytes();
    final buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
    final descriptor = await ui.ImageDescriptor.encoded(buffer);
    ui.Codec? codec;
    ui.Image? image;
    try {
      final ratio = min(1.0, 2048 / max(descriptor.width, descriptor.height));
      codec = await descriptor.instantiateCodec(
        targetWidth: max(1, (descriptor.width * ratio).round()),
        targetHeight: max(1, (descriptor.height * ratio).round()),
      );
      image = (await codec.getNextFrame()).image;
      final data = await image.toByteData(format: ui.ImageByteFormat.png);
      if (data == null) throw StateError('Could not read this photo.');
      final root = await _root();
      await root.create(recursive: true);
      final id =
          'photo-${DateTime.now().microsecondsSinceEpoch}-${Random.secure().nextInt(1 << 32)}';
      final f = File('${root.path}/$id.png');
      await f.writeAsBytes(data.buffer.asUint8List(), flush: true);
      return NotePhoto(id: id, path: f.path, addedAt: DateTime.now());
    } finally {
      image?.dispose();
      codec?.dispose();
      descriptor.dispose();
      buffer.dispose();
    }
  }

  Future<void> deleteOwned(NotePhoto photo) async {
    final f = File(photo.path);
    if (!await f.exists()) return;
    final root = await (await _root()).resolveSymbolicLinks();
    final actual = await f.resolveSymbolicLinks();
    if (!actual.startsWith('$root/') ||
        await FileSystemEntity.type(f.path, followLinks: false) !=
            FileSystemEntityType.file)
      throw StateError('External image is never deleted.');
    await f.delete();
  }

  /// Recover a camera/gallery return after Android reclaimed this app process.
  Future<int> recover(List<Note> notes, Future<void> Function() persist) async {
    final prefs = await SharedPreferences.getInstance();
    final id = prefs.getString(pendingNoteKey);
    if (id == null) return 0;
    final response = await ImagePicker().retrieveLostData();
    final note = notes.where((n) => n.id == id).firstOrNull;
    if (response.exception != null)
      throw StateError(
        'The interrupted photo could not be recovered. Try adding it again.',
      );
    if (note == null) {
      await clearPending();
      return 0;
    }
    final added = <NotePhoto>[];
    try {
      if (note.photos.length + (response.files?.length ?? 0) > 100)
        throw StateError(
          'Too many photos to recover in this note. Each note can save up to 100.',
        );
      for (final f in response.files ?? <XFile>[]) {
        added.add(await copyPhoto(f));
      }
      note.photos.addAll(added);
      await persist();
      await clearPending();
      return added.length;
    } catch (_) {
      for (final p in added) {
        note.photos.remove(p);
        await deleteOwned(p);
      }
      rethrow;
    }
  }
}

Future<FieldLocation> captureFieldLocation() async {
  if (!await Geolocator.isLocationServiceEnabled())
    throw StateError('Turn on Location on this phone, then try again.');
  var permission = await Geolocator.checkPermission();
  if (permission == LocationPermission.denied) {
    await AppPermissions.requestOnce(permissions.Permission.locationWhenInUse);
    permission = await Geolocator.checkPermission();
  }
  if (permission == LocationPermission.denied ||
      permission == LocationPermission.deniedForever)
    throw StateError(
      'Location permission is off. You can add a place name instead, or allow location in phone settings.',
    );
  final p = await Geolocator.getCurrentPosition(
    locationSettings: const LocationSettings(
      accuracy: LocationAccuracy.high,
      timeLimit: Duration(seconds: 30),
    ),
  );
  final accuracy = await Geolocator.getLocationAccuracy();
  final now = DateTime.now();
  final result = FieldLocation(
    latitude: p.latitude,
    longitude: p.longitude,
    accuracyMeters: p.accuracy,
    measuredAt: p.timestamp,
    savedAt: now,
    approximate: accuracy == LocationAccuracyStatus.reduced,
  );
  if (!result.valid || !result.freshAt(now))
    throw StateError(
      'The phone returned an old or invalid location. Nothing was replaced; try again outdoors or add a place name.',
    );
  final place = await lookupPlace(result.latitude, result.longitude);
  return FieldLocation(
    latitude: result.latitude,
    longitude: result.longitude,
    accuracyMeters: result.accuracyMeters,
    measuredAt: result.measuredAt,
    savedAt: result.savedAt,
    approximate: result.approximate,
    resolvedPlace: place,
  );
}
