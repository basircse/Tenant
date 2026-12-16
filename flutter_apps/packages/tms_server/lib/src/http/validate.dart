import '../common/dates.dart';
import '../common/money.dart';
import '../util.dart';
import 'api_error.dart';

/// Field checks with the same messages the cloud server's bean validation gave, collected
/// per field (first failure wins) and thrown together by [done].
class Check {
  Check(this.body);

  final Map<String, Object?> body;
  final _errors = <String, String>{};

  void _fail(String field, String message) => _errors.putIfAbsent(field, () => message);

  /// The field as trimmed-or-not text; numbers and booleans are rejected as malformed.
  String? text(String field) {
    final v = body[field];
    if (v == null) return null;
    if (v is! String) throw ApiError.badRequest('Malformed request');
    return v;
  }

  void notBlank(String field) {
    if (isBlank(text(field))) _fail(field, 'must not be blank');
  }

  void notNull(String field) {
    if (body[field] == null) _fail(field, 'must not be null');
  }

  void size(String field, {int min = 0, required int max}) {
    final v = text(field);
    if (v != null && (v.length < min || v.length > max)) _fail(field, 'size must be between $min and $max');
  }

  void pattern(String field, String regex, String message) {
    final v = text(field);
    if (v != null && !RegExp('^(?:$regex)\$').hasMatch(v)) _fail(field, message);
  }

  void email(String field) {
    final v = text(field);
    if (v != null && v.isNotEmpty && !RegExp(r'^[^@\s]+@[^@\s]+$').hasMatch(v)) {
      _fail(field, 'must be a well-formed email address');
    }
  }

  /// [missingAs]: the value an absent field counts as (a Java `int` field reads as 0).
  void range(String field, {int? min, int? max, int? missingAs}) {
    final v = body[field] ?? missingAs;
    if (v == null) return;
    if (v is! num) throw ApiError.badRequest('Malformed request');
    if (min != null && v < min) {
      _fail(field, 'must be greater than or equal to $min');
    } else if (max != null && v > max) {
      _fail(field, 'must be less than or equal to $max');
    }
  }

  /// A money field in minor units. [positive]: at least 0.01 ("must be greater than zero");
  /// otherwise zero or more. Null when absent (or "must not be null" when [required]).
  int? money(String field, {bool positive = false, bool required = false}) {
    final cents = Money.parse(body[field]);
    if (cents == null) {
      if (required) _fail(field, 'must not be null');
      return null;
    }
    if (positive && cents < 1) _fail(field, 'must be greater than zero');
    if (!positive && cents < 0) _fail(field, 'must be greater than or equal to 0');
    return cents;
  }

  /// A `yyyy-MM-dd` date field. [past]: must be before today.
  Day? date(String field, {bool required = false, bool past = false}) {
    final d = parseDay(body[field]);
    if (d == null) {
      if (required) _fail(field, 'must not be null');
      return null;
    }
    if (past && !d.isBefore(today())) _fail(field, 'must be a past date');
    return d;
  }

  /// Adds a nested object's failures as `<prefix>.<field>`.
  void absorb(String prefix, Check nested) =>
      nested._errors.forEach((field, message) => _fail('$prefix.$field', message));

  void done() {
    if (_errors.isNotEmpty) throw ApiError.validation(Map.of(_errors));
  }
}

/// Reads an enum field by its API name (e.g. `ADMIN`); an unknown name is a malformed request.
T? enumField<T extends Enum>(List<T> values, Object? v) {
  if (v == null) return null;
  for (final e in values) {
    if (e.name.toUpperCase() == v.toString()) return e;
  }
  throw ApiError.badRequest('Malformed request');
}

int intField(Object? v, {int fallback = 0}) {
  if (v == null) return fallback;
  if (v is int) return v;
  if (v is num && v == v.roundToDouble()) return v.toInt();
  throw ApiError.badRequest('Malformed request');
}

bool boolField(Object? v, {bool fallback = false}) {
  if (v == null) return fallback;
  if (v is bool) return v;
  throw ApiError.badRequest('Malformed request');
}
