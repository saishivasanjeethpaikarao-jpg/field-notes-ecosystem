import 'package:flutter/services.dart';

/// Android's system geocoder, not an added third-party HTTP endpoint.
/// Devices may use their configured location service/network to resolve names.
Future<String> lookupPlace(double latitude, double longitude) async {
  try {
    final result = await const MethodChannel('ai.arena.fieldnotes/location')
        .invokeMethod<String>('placeName', {
          'latitude': latitude,
          'longitude': longitude,
        })
        .timeout(const Duration(seconds: 8));
    return (result ?? '').trim();
  } catch (_) {
    return '';
  }
}
