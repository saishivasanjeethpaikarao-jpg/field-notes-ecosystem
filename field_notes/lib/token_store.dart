import 'package:flutter_secure_storage/flutter_secure_storage.dart';

/// The per-phone cloud bearer token lives in OS secure storage
/// (Android Keystore-backed), never in settings.json and never in logs.
/// A lost phone is revoked server-side; this store is only the local copy.
abstract class TokenStore {
  Future<String?> read();
  Future<void> save(String token);
  Future<void> clear();
}

class SecureTokenStore implements TokenStore {
  SecureTokenStore([FlutterSecureStorage? storage])
      : _storage = storage ?? const FlutterSecureStorage();

  final FlutterSecureStorage _storage;
  static const _key = 'cloud_bearer_token';

  @override
  Future<String?> read() => _storage.read(key: _key);

  @override
  Future<void> save(String token) =>
      _storage.write(key: _key, value: token);

  @override
  Future<void> clear() => _storage.delete(key: _key);
}

/// In-memory store for tests and for devices where the platform store is
/// unavailable (token then lives only for the session - honest fallback,
/// the app says linking did not persist).
class MemoryTokenStore implements TokenStore {
  String? _token;

  @override
  Future<String?> read() async => _token;

  @override
  Future<void> save(String token) async {
    _token = token;
  }

  @override
  Future<void> clear() async {
    _token = null;
  }
}
