import '../http/api_error.dart';
import '../util.dart';

/// Business dates (due dates, overdue, expiry) in the business's time zone. A phone server uses
/// the phone's own zone; set [businessOffset] in tests (Bangladesh is UTC+6, no daylight saving).
Duration businessOffset = DateTime.now().timeZoneOffset;

/// A calendar date, held as UTC midnight so arithmetic ignores clocks and zones.
typedef Day = DateTime;

Day today() {
  final t = clock().toUtc().add(businessOffset);
  return Day.utc(t.year, t.month, t.day);
}

Day day(int y, int m, int d) => Day.utc(y, m, d);

/// `2026-10-05` → date; anything else is a malformed request. Null stays null.
Day? parseDay(Object? v) {
  if (v == null) return null;
  final m = v is String ? RegExp(r'^(\d{4})-(\d{2})-(\d{2})$').firstMatch(v) : null;
  if (m == null) throw ApiError.badRequest('Malformed request');
  final d = Day.utc(int.parse(m[1]!), int.parse(m[2]!), int.parse(m[3]!));
  if (d.month != int.parse(m[2]!) || d.day != int.parse(m[3]!)) throw ApiError.badRequest('Malformed request');
  return d;
}

/// `2026-10` → first day of that month.
Day? parseMonth(Object? v) {
  if (v == null) return null;
  final m = v is String ? RegExp(r'^(\d{4})-(\d{2})$').firstMatch(v) : null;
  if (m == null || int.parse(m[2]!) < 1 || int.parse(m[2]!) > 12) throw ApiError.badRequest('Malformed request');
  return Day.utc(int.parse(m[1]!), int.parse(m[2]!));
}

/// The stored / JSON form `2026-10-05`.
String iso(Day d) =>
    '${d.year.toString().padLeft(4, '0')}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

/// `2026-10`.
String isoMonth(Day d) => '${d.year.toString().padLeft(4, '0')}-${d.month.toString().padLeft(2, '0')}';

Day dayOf(Object stored) => parseDay(stored)!;

const _months = [
  'January', 'February', 'March', 'April', 'May', 'June',
  'July', 'August', 'September', 'October', 'November', 'December',
];

/// `05-Oct-2026` (messages).
String showDay(Day d) => '${d.day.toString().padLeft(2, '0')}-${_months[d.month - 1].substring(0, 3)}-${d.year}';

/// `October 2026`.
String showMonth(Day d) => '${_months[d.month - 1]} ${d.year}';

int daysBetween(Day from, Day to) => to.difference(from).inDays;

Day addDays(Day d, int n) => Day.utc(d.year, d.month, d.day + n);

Day lastDayOfMonth(Day first) => Day.utc(first.year, first.month + 1, 0);

Day addMonths(Day first, int n) => Day.utc(first.year, first.month + n);
