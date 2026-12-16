import '../http/api_error.dart';

/// Money is kept as integer minor units (poisha/cents) so sums are exact; the API speaks
/// numbers with two decimals (`12000.0` / `12000.5`), as the cloud server's BigDecimal did.
class Money {
  Money._();

  /// A JSON value (number, or numeric text) to minor units, rounded half-up to 2 decimals;
  /// null stays null. Anything else is a malformed request.
  static int? parse(Object? v) {
    if (v == null) return null;
    String text;
    if (v is num) {
      if (!v.isFinite) throw ApiError.badRequest('Malformed request');
      text = v is int ? '$v' : v.toStringAsFixed(6);
    } else if (v is String && RegExp(r'^\s*-?\d+(\.\d+)?\s*$').hasMatch(v)) {
      text = v.trim();
    } else {
      throw ApiError.badRequest('Malformed request');
    }
    final negative = text.startsWith('-');
    if (negative) text = text.substring(1);
    final dot = text.indexOf('.');
    final whole = int.parse(dot < 0 ? text : text.substring(0, dot));
    final frac = dot < 0 ? '' : text.substring(dot + 1);
    var cents = whole * 100 + int.parse((frac.padRight(2, '0')).substring(0, 2));
    if (frac.length > 2 && int.parse(frac[2]) >= 5) cents += 1;
    return negative ? -cents : cents;
  }

  /// Minor units as the JSON number the apps read.
  static num json(int cents) => cents % 100 == 0 ? cents ~/ 100 * 1.0 : cents / 100;

  /// `৳ 12,000` / `৳ 12,500.5`: grouped, trailing zeros dropped (receipts, notifications).
  static String format(int cents, String currency) {
    final negative = cents < 0;
    final abs = cents.abs();
    var text = _group(abs ~/ 100);
    final frac = abs % 100;
    if (frac != 0) text += '.${frac % 10 == 0 ? '${frac ~/ 10}' : frac.toString().padLeft(2, '0')}';
    return '$currency ${negative ? '-' : ''}$text';
  }

  /// `12,000.00`: grouped, always two decimals (PDFs).
  static String fixed(int cents) {
    final abs = cents.abs();
    return '${cents < 0 ? '-' : ''}${_group(abs ~/ 100)}.${(abs % 100).toString().padLeft(2, '0')}';
  }

  static String _group(int n) {
    final s = n.toString();
    final out = StringBuffer();
    for (var i = 0; i < s.length; i++) {
      if (i > 0 && (s.length - i) % 3 == 0) out.write(',');
      out.write(s[i]);
    }
    return out.toString();
  }
}
