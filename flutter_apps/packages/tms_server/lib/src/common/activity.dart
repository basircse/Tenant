import '../auth/auth_user.dart';
import '../db/database.dart';
import '../util.dart';

/// The audit log (SRS §17): who did what, written in the caller's transaction.
class Audit {
  Audit(this.db);

  final Db db;

  /// Logs as [user], or as "System" when null (nightly jobs).
  void log(AuthUser? user, String action, String? entityType, String? entityId, String? details) =>
      logAs(user?.orgId ?? _orgId(), user?.userId, user?.name ?? 'System', action, entityType, entityId, details);

  void logAs(String orgId, String? userId, String userName, String action, String? entityType, String? entityId,
      String? details) {
    db.execute(
        'INSERT INTO audit_logs (id, org_id, user_id, user_name, action, entity_type, entity_id, details, created_at) '
        'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)',
        [newId(), orgId, userId, userName, action, entityType, entityId, details, instant()]);
  }

  String _orgId() => db.scalar('SELECT id FROM organizations LIMIT 1') as String;
}

/// In-app notifications. The apps poll for them (there is no push service on a phone server).
class Notifications {
  Notifications(this.db);

  final Db db;

  /// Skipped when the user already got one with the same [dedupKey].
  void notifyUser(String userId, String title, String body, [String? dedupKey]) {
    if (dedupKey != null &&
        db.one('SELECT 1 FROM notifications WHERE user_id = ? AND dedup_key = ?', [userId, dedupKey]) != null) {
      return;
    }
    final orgId = db.scalar('SELECT org_id FROM users WHERE id = ?', [userId]);
    if (orgId == null) return;
    final now = instant();
    db.execute(
        'INSERT INTO notifications (id, org_id, user_id, title, body, dedup_key, is_read, created_at, updated_at) '
        'VALUES (?, ?, ?, ?, ?, ?, 0, ?, ?)',
        [newId(), orgId, userId, title, body, dedupKey, now, now]);
  }

  /// Active admins, plus active managers assigned to [propertyId] (all managers when null).
  void notifyStaff(String? propertyId, String title, String body, [String? dedupKey]) {
    final staff = db.query(
        "SELECT id, role FROM users WHERE role IN ('ADMIN', 'MANAGER') AND status = 'ACTIVE'");
    for (final u in staff) {
      final relevant = u['role'] == 'ADMIN' ||
          propertyId == null ||
          db.one('SELECT 1 FROM user_properties WHERE user_id = ? AND property_id = ?', [u['id'], propertyId]) !=
              null;
      if (relevant) notifyUser(u['id'] as String, title, body, dedupKey);
    }
  }

  void notifyAdmins(String title, String body, [String? dedupKey]) {
    for (final u in db.query("SELECT id FROM users WHERE role = 'ADMIN' AND status = 'ACTIVE'")) {
      notifyUser(u['id'] as String, title, body, dedupKey);
    }
  }

  void notifyTenant(String tenantId, String title, String body, [String? dedupKey]) {
    final userId = db.scalar('SELECT id FROM users WHERE tenant_id = ?', [tenantId]);
    if (userId != null) notifyUser(userId as String, title, body, dedupKey);
  }
}
