import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// One-time enrollment: a short family code becomes this phone's own
/// bearer token. The code is delivered through the vault copy flow to the
/// family - it never appears in a chat message and is single-use.
///
/// The endpoint address is app configuration, not a secret. The returned
/// token is stored in OS secure storage (see token_store.dart).
class EnrollmentService {
  EnrollmentService({
    required this.endpoint,
    HttpClient Function()? clientFactory,
  }) : _clientFactory = clientFactory ?? HttpClient.new;

  final String endpoint;
  final HttpClient Function() _clientFactory;

  /// Test hook: tests never touch the network.
  static Future<String> Function(Uri url, String code, String deviceLabel)?
  debugEnrollOverride;

  /// Exchanges [code] for a bearer token. Throws [EnrollmentException]
  /// with a user-readable message on any failure.
  Future<String> enroll(String code, {String deviceLabel = 'phone'}) async {
    final url = Uri.parse('$endpoint/v1/enroll');
    if (debugEnrollOverride != null) {
      return debugEnrollOverride!(url, code.trim(), deviceLabel);
    }
    final client = _clientFactory();
    try {
      final req = await client.postUrl(url);
      req.headers.contentType = ContentType.json;
      req.headers.set('X-Device-Label', deviceLabel);
      req.write(jsonEncode({'code': code.trim()}));
      final resp = await req.close().timeout(const Duration(seconds: 20));
      final body = await resp.transform(utf8.decoder).join();
      if (resp.statusCode == 200) {
        final token = (jsonDecode(body) as Map<String, dynamic>)['token'];
        if (token is String && token.isNotEmpty) return token;
        throw EnrollmentException(
          'The service answer was incomplete. Try again.',
        );
      }
      if (resp.statusCode == 403 || resp.statusCode == 400) {
        throw EnrollmentException(
          'That code did not work - it may have expired or already been used. Ask for a fresh one.',
        );
      }
      if (resp.statusCode == 429) {
        throw EnrollmentException(
          'Too many attempts - wait a minute and try again.',
        );
      }
      throw EnrollmentException(
        'Could not link right now. Check the connection and try again.',
      );
    } on EnrollmentException {
      rethrow;
    } catch (_) {
      throw EnrollmentException(
        'Could not reach the service. Check the connection and try again.',
      );
    } finally {
      client.close();
    }
  }
}

class EnrollmentException implements Exception {
  EnrollmentException(this.message);
  final String message;
  @override
  String toString() => message;
}
