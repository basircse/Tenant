import '../auth/auth_user.dart';
import '../db/database.dart';
import '../http/api_error.dart';

/// Which properties a caller may see: administrators all, managers only those assigned to them.
class Scope {
  Scope(this.db, this.user)
      : properties = user.isAdmin
            ? null
            : user.isManager
                ? {
                    for (final r in db.query('SELECT property_id FROM user_properties WHERE user_id = ?', [user.userId]))
                      r['property_id'] as String,
                  }
                : const {};

  final Db db;
  final AuthUser user;

  /// Null means "every property".
  final Set<String>? properties;

  bool allows(String? propertyId) => properties == null || (propertyId != null && properties!.contains(propertyId));

  void check(String propertyId) {
    if (!allows(propertyId)) throw ApiError.forbidden('You are not assigned to this property');
  }
}

/// Per-organisation numbering: `P-1001`, `INV-1`, `RCPT-000001`… Call inside the insert's
/// transaction, so a failed request does not use up a number.
String nextCode(Db db, String orgId, String prefix, {required int start, int pad = 0}) {
  final current = db.scalar('SELECT counter_value FROM code_counters WHERE org_id = ? AND prefix = ?', [orgId, prefix]);
  final int value;
  if (current == null) {
    value = start;
    db.execute('INSERT INTO code_counters (org_id, prefix, counter_value) VALUES (?, ?, ?)', [orgId, prefix, value]);
  } else {
    value = (current as int) + 1;
    db.execute('UPDATE code_counters SET counter_value = ? WHERE org_id = ? AND prefix = ?', [value, orgId, prefix]);
  }
  return '$prefix-${value.toString().padLeft(pad, '0')}';
}
