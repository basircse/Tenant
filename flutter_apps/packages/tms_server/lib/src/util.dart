import 'dart:math';

final _random = Random.secure();

/// A random (version 4) UUID, the id format of every record.
String newId() {
  final b = List<int>.generate(16, (_) => _random.nextInt(256));
  b[6] = (b[6] & 0x0f) | 0x40;
  b[8] = (b[8] & 0x3f) | 0x80;
  final h = b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();
  return '${h.substring(0, 8)}-${h.substring(8, 12)}-${h.substring(12, 16)}-${h.substring(16, 20)}-${h.substring(20)}';
}

List<int> randomBytes(int n) => List<int>.generate(n, (_) => _random.nextInt(256));

int randomInt(int max) => _random.nextInt(max);

/// The clock, replaceable in tests.
DateTime Function() clock = () => DateTime.now().toUtc();

/// A timestamp as stored and sent: ISO-8601 UTC with microseconds, e.g. `2026-12-16T08:30:00.123456Z`.
String instant([DateTime? t]) {
  final u = (t ?? clock()).toUtc();
  String two(int v) => v.toString().padLeft(2, '0');
  final micros = (u.millisecond * 1000 + u.microsecond).toString().padLeft(6, '0');
  return '${u.year.toString().padLeft(4, '0')}-${two(u.month)}-${two(u.day)}'
      'T${two(u.hour)}:${two(u.minute)}:${two(u.second)}.${micros}Z';
}

DateTime parseInstant(String s) => DateTime.parse(s).toUtc();

/// Null for null or blank text, otherwise trimmed.
String? blankToNull(Object? v) {
  if (v == null) return null;
  final s = v.toString().trim();
  return s.isEmpty ? null : s;
}

bool isBlank(Object? v) => v == null || v.toString().trim().isEmpty;
