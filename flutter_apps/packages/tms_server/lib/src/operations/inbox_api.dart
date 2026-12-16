import '../db/database.dart';
import '../http/api_error.dart';
import '../http/router.dart';
import '../util.dart';

/// Each user's notifications (`/api/notifications`; the apps poll every 2 minutes) and the
/// administrators' audit log (`/api/audit`).
class InboxApi {
  InboxApi(this.db);

  final Db db;

  void register(Router r) {
    r.get('/api/notifications', Access.user, (req) {
      final limit = _int(req.query['limit'], 100).clamp(1, 500);
      final me = req.user.userId;
      return {
        'unread': db.scalar('SELECT COUNT(*) FROM notifications WHERE user_id = ? AND is_read = 0', [me]),
        'items': [
          for (final n in db.query(
              'SELECT * FROM notifications WHERE user_id = ? ORDER BY created_at DESC LIMIT ?', [me, limit]))
            {
              'id': n['id'],
              'title': n['title'],
              'body': n['body'],
              'read': n['is_read'] == 1,
              'createdAt': n['created_at'],
            },
        ],
      };
    });
    r.post('/api/notifications/read-all', Access.user, (req) {
      db.execute('UPDATE notifications SET is_read = 1, updated_at = ? WHERE user_id = ? AND is_read = 0',
          [instant(), req.user.userId]);
      return Reply.noContent;
    });
    r.post('/api/notifications/{id}/read', Access.user, (req) {
      final changed = db.one('SELECT 1 FROM notifications WHERE id = ? AND user_id = ?', [req.param('id'), req.user.userId]);
      if (changed == null) throw ApiError.notFound('Notification');
      db.execute('UPDATE notifications SET is_read = 1, updated_at = ? WHERE id = ?', [instant(), req.param('id')]);
      return Reply.noContent;
    });

    r.get('/api/audit', Access.admin, (req) {
      final type = blankToNull(req.query['entityType']);
      final q = blankToNull(req.query['q'])?.toLowerCase();
      final limit = _int(req.query['limit'], 200).clamp(1, 1000);
      final like = q == null ? null : '%$q%';
      return [
        for (final a in db.query(
            'SELECT * FROM audit_logs WHERE (? IS NULL OR entity_type = ?) AND (? IS NULL OR lower(action) LIKE ? '
            'OR lower(user_name) LIKE ? OR lower(entity_id) LIKE ? OR lower(details) LIKE ?) '
            'ORDER BY created_at DESC LIMIT ?',
            [type, type, like, like, like, like, like, limit]))
          {
            'id': a['id'],
            'at': a['created_at'],
            'userName': a['user_name'],
            'action': a['action'],
            'entityType': a['entity_type'],
            'entityId': a['entity_id'],
            'details': a['details'],
          },
      ];
    });
  }

  static int _int(String? v, int fallback) {
    if (v == null) return fallback;
    return int.tryParse(v) ?? (throw ApiError.badRequest('Malformed request'));
  }
}
