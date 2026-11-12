import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';

/// Only this phone holds its random installation proof. The service stores
/// its hash. No code to copy, no audio or transcript in access requests.
class DeviceConnection {
  static const _store = FlutterSecureStorage();
  static const _key = 'cloud_device_installation';
  static Future<String> Function(String action, String secret, String label)?
  debugRequest;
  Future<String> secret() async {
    final saved = await _store.read(key: _key);
    if (saved != null && RegExp(r'^[a-f0-9]{64}$').hasMatch(saved))
      return saved;
    final random = Random.secure();
    final value = List.generate(
      32,
      (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
    await _store.write(key: _key, value: value);
    return value;
  }

  Future<String> request(
    String endpoint,
    String action,
    String proof, {
    String label = 'Family Field Notes phone',
  }) async {
    if (debugRequest != null) return debugRequest!(action, proof, label);
    final client = HttpClient();
    try {
      final req = await client
          .postUrl(Uri.parse('$endpoint/v1/device/$action'))
          .timeout(const Duration(seconds: 20));
      req.headers.contentType = ContentType.json;
      req.write(
        jsonEncode({'secret': proof, if (action == 'request') 'label': label}),
      );
      final response = await req.close().timeout(const Duration(seconds: 20));
      final text = await response
          .transform(utf8.decoder)
          .join()
          .timeout(const Duration(seconds: 20));
      if (response.statusCode != 200)
        throw StateError('Connection could not be checked. Try again.');
      return (jsonDecode(text) as Map<String, dynamic>)['status'] as String;
    } finally {
      client.close();
    }
  }
}
