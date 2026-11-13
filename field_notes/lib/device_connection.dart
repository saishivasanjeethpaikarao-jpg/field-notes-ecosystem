import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

/// Only this phone holds its random installation proof. The service stores
/// its hash. No code to copy, no audio or transcript in access requests.
class DeviceConnection {
  static const _store = FlutterSecureStorage();
  static const _key = 'cloud_device_installation';
  static Future<String> Function(String action, String secret, String label)?
  debugRequest;

  /// Test seam used only when a Google ID token accompanies the request.
  static Future<String> Function(
    String action,
    String secret,
    String label,
    String idToken,
  )?
  debugIdentityRequest;

  /// Why the service kept a request pending, when it said so
  /// (not-on-family-list, identity-invalid, identity-unavailable).
  String? reason;
  static String? debugReason;

  /// Hash the service stores for this install. It is also the nonce asked of
  /// Google. Native support for echoing this nonce needs runtime verification.
  Future<String> proofHash() async =>
      sha256.convert(utf8.encode('Bearer ${await secret()}')).toString();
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
    String? idToken,
  }) async {
    reason = null;
    if (idToken != null && debugIdentityRequest != null) {
      final status = await debugIdentityRequest!(action, proof, label, idToken);
      reason = debugReason;
      return status;
    }
    if (debugRequest != null) return debugRequest!(action, proof, label);
    final client = HttpClient();
    try {
      final req = await client
          .postUrl(Uri.parse('$endpoint/v1/device/$action'))
          .timeout(const Duration(seconds: 20));
      req.headers.contentType = ContentType.json;
      req.write(
        jsonEncode({
          'secret': proof,
          if (action == 'request') 'label': label,
          if (action == 'request' && idToken != null) 'idToken': idToken,
        }),
      );
      final response = await req.close().timeout(const Duration(seconds: 20));
      final text = await response
          .transform(utf8.decoder)
          .join()
          .timeout(const Duration(seconds: 20));
      if (response.statusCode != 200)
        throw StateError('Connection could not be checked. Try again.');
      final data = jsonDecode(text) as Map<String, dynamic>;
      reason = data['reason'] as String?;
      return data['status'] as String;
    } finally {
      client.close();
    }
  }
}
