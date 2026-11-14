/// Measured location belongs to its capture time, never inferred from speech.
class FieldLocation {
  const FieldLocation({
    required this.latitude,
    required this.longitude,
    required this.accuracyMeters,
    required this.measuredAt,
    required this.savedAt,
    this.approximate = false,
    this.resolvedPlace = '',
  });
  final double latitude, longitude, accuracyMeters;
  final DateTime measuredAt, savedAt;
  final bool approximate;
  final String resolvedPlace;
  bool get valid =>
      latitude.isFinite &&
      longitude.isFinite &&
      latitude >= -90 &&
      latitude <= 90 &&
      longitude >= -180 &&
      longitude <= 180 &&
      accuracyMeters.isFinite &&
      accuracyMeters >= 0;
  bool freshAt(DateTime time) =>
      !measuredAt.isAfter(time.add(const Duration(seconds: 30))) &&
      time.difference(measuredAt) <= const Duration(minutes: 2);
  bool get needsReview =>
      approximate || accuracyMeters > 100 || !freshAt(savedAt);
  String get coordinates =>
      '${latitude.toStringAsFixed(6)}, ${longitude.toStringAsFixed(6)}';
  Map<String, dynamic> toJson() => {
    'latitude': latitude,
    'longitude': longitude,
    'accuracyMeters': accuracyMeters,
    'measuredAt': measuredAt.toIso8601String(),
    'savedAt': savedAt.toIso8601String(),
    'approximate': approximate,
    'resolvedPlace': resolvedPlace,
  };
  static FieldLocation? fromJson(Object? value) {
    try {
      final j = value as Map<String, dynamic>;
      final p = FieldLocation(
        latitude: (j['latitude'] as num).toDouble(),
        longitude: (j['longitude'] as num).toDouble(),
        accuracyMeters: (j['accuracyMeters'] as num).toDouble(),
        measuredAt: DateTime.parse(j['measuredAt'] as String),
        savedAt: DateTime.parse(j['savedAt'] as String),
        approximate: j['approximate'] == true,
        resolvedPlace: j['resolvedPlace'] is String
            ? j['resolvedPlace'] as String
            : '',
      );
      return p.valid ? p : null;
    } catch (_) {
      return null;
    }
  }
}

class NotePhoto {
  const NotePhoto({
    required this.id,
    required this.path,
    required this.addedAt,
    this.caption = '',
  });
  final String id, path, caption;
  final DateTime addedAt;
  Map<String, dynamic> toJson() => {
    'id': id,
    'path': path,
    'addedAt': addedAt.toIso8601String(),
    'caption': caption,
  };
  static NotePhoto? fromJson(Object? value) {
    try {
      final j = value as Map<String, dynamic>;
      return NotePhoto(
        id: j['id'] as String,
        path: j['path'] as String,
        addedAt: DateTime.parse(j['addedAt'] as String),
        caption: j['caption'] as String? ?? '',
      );
    } catch (_) {
      return null;
    }
  }
}
