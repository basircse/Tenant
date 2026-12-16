import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import '../util.dart';

/// Password hashes: PBKDF2-HMAC-SHA256, stored as `pbkdf2$<iterations>$<salt b64>$<hash b64>`.
/// Pure Dart (no native code), and slow enough to make guessing expensive on a phone.
class Passwords {
  static const iterations = 60000;

  static String hash(String password) {
    final salt = Uint8List.fromList(randomBytes(16));
    final h = _pbkdf2(utf8.encode(password), salt, iterations);
    return 'pbkdf2\$$iterations\$${base64.encode(salt)}\$${base64.encode(h)}';
  }

  static bool matches(String password, String stored) {
    final parts = stored.split('\$');
    if (parts.length != 4 || parts[0] != 'pbkdf2') return false;
    final expected = base64.decode(parts[3]);
    final actual = _pbkdf2(utf8.encode(password), base64.decode(parts[2]), int.parse(parts[1]));
    return constantTimeEquals(actual, expected);
  }

  /// One 32-byte block is all a SHA-256 hash needs.
  static List<int> _pbkdf2(List<int> password, List<int> salt, int rounds) {
    final mac = Hmac(sha256, password);
    var u = mac.convert([...salt, 0, 0, 0, 1]).bytes;
    final out = List<int>.of(u);
    for (var i = 1; i < rounds; i++) {
      u = mac.convert(u).bytes;
      for (var j = 0; j < out.length; j++) {
        out[j] ^= u[j];
      }
    }
    return out;
  }
}

bool constantTimeEquals(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  var diff = 0;
  for (var i = 0; i < a.length; i++) {
    diff |= a[i] ^ b[i];
  }
  return diff == 0;
}

String sha256Hex(String value) => sha256.convert(utf8.encode(value)).toString();

String base64UrlNoPad(List<int> bytes) => base64Url.encode(bytes).replaceAll('=', '');

/// HS256 JSON Web Tokens: the access tokens the apps send as `Authorization: Bearer …`.
class Jwt {
  Jwt(List<int> secret) : _mac = Hmac(sha256, secret);

  final Hmac _mac;
  static final _header = base64UrlNoPad(utf8.encode('{"alg":"HS256"}'));

  String sign(Map<String, Object?> claims) {
    final payload = base64UrlNoPad(utf8.encode(jsonEncode(claims)));
    final signature = base64UrlNoPad(_mac.convert(utf8.encode('$_header.$payload')).bytes);
    return '$_header.$payload.$signature';
  }

  /// The claims of a token with a valid signature that has not expired, else null.
  Map<String, Object?>? verify(String token) {
    final parts = token.split('.');
    if (parts.length != 3) return null;
    final expected = _mac.convert(utf8.encode('${parts[0]}.${parts[1]}')).bytes;
    try {
      if (!constantTimeEquals(base64Url.decode(base64Url.normalize(parts[2])), expected)) return null;
      final claims = jsonDecode(utf8.decode(base64Url.decode(base64Url.normalize(parts[1]))));
      if (claims is! Map<String, Object?>) return null;
      final exp = claims['exp'];
      if (exp is! int || exp * 1000 <= clock().millisecondsSinceEpoch) return null;
      return claims;
    } on FormatException {
      return null;
    }
  }
}
