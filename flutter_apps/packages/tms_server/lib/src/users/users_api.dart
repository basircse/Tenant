import '../auth/auth_api.dart';
import '../auth/auth_user.dart';
import '../auth/crypto.dart';
import '../common/activity.dart';
import '../db/database.dart';
import '../http/api_error.dart';
import '../http/router.dart';
import '../http/validate.dart';
import '../util.dart';

/// User and role management for administrators (`/api/users`, SRS §16).
class UsersApi {
  UsersApi(this.db, this.audit, this.auth);

  final Db db;
  final Audit audit;
  final AuthApi auth;

  void register(Router r) {
    r.get('/api/users', Access.admin, (req) => [
          for (final u in db.query('SELECT * FROM users ORDER BY role, name')) view(u),
        ]);
    r.get('/api/users/{id}', Access.admin, (req) => view(_load(req.param('id'))));
    r.post('/api/users', Access.admin, _create);
    r.put('/api/users/{id}', Access.admin, _update);
    r.post('/api/users/{id}/status', Access.admin, _setStatus);
    r.post('/api/users/{id}/block', Access.admin, _block);
    r.post('/api/users/{id}/unblock', Access.admin, _unblock);
    r.post('/api/users/{id}/reset-password', Access.admin, _resetPassword);
  }

  Map<String, Object?> view(Row u) => {
        'id': u['id'],
        'name': u['name'],
        'username': u['username'],
        'email': u['email'],
        'mobile': u['mobile'],
        'role': u['role'],
        'status': u['status'],
        'tenantId': u['tenant_id'],
        'propertyIds': [
          for (final p in db.query('SELECT property_id FROM user_properties WHERE user_id = ?', [u['id']]))
            p['property_id'],
        ],
        'mustChangePassword': u['must_change_password'] == 1,
        'createdAt': u['created_at'],
        'blockedReason': u['blocked_reason'],
        'blockedBy': u['blocked_by'],
        'blockedAt': u['blocked_at'],
        'blockedByVendor': false,
      };

  Row _load(String id) => db.one('SELECT * FROM users WHERE id = ?', [id]) ?? (throw ApiError.notFound('User'));

  /// The body of a create or update request, validated as the cloud server's UserRequest.
  Future<_UserRequest> _read(Req req) async {
    final body = await req.json();
    final c = Check(body)
      ..notBlank('name')
      ..size('name', max: 150)
      ..notBlank('username')
      ..size('username', min: 3, max: 60)
      ..pattern('username', AuthApi.usernamePattern, AuthApi.usernameMessage)
      ..email('email')
      ..pattern('mobile', '|${AuthApi.mobilePattern}', 'invalid mobile number')
      ..notNull('role');
    c.done();
    final roleName = body['role'] as String;
    if (roleName == 'VENDOR') throw ApiError.badRequest('Invalid role');
    final role = enumField(Role.values, roleName)!;
    final ids = body['propertyIds'];
    return _UserRequest(
      name: c.text('name')!.trim(),
      username: c.text('username')!.trim(),
      email: blankToNull(c.text('email')),
      mobile: blankToNull(c.text('mobile')),
      role: role,
      propertyIds: ids is List ? {for (final id in ids) id.toString()} : const {},
      tenantId: c.text('tenantId'),
      password: c.text('password'),
    );
  }

  /// Writes the shared fields; returns the property ids to store for a manager.
  void _apply(String userId, Row? existing, _UserRequest r) {
    if (existing == null || r.username.toLowerCase() != (existing['username'] as String).toLowerCase()) {
      if (db.one('SELECT 1 FROM users WHERE username = ?', [r.username]) != null) {
        throw ApiError.conflict('Username "${r.username}" is already taken');
      }
    }
    final props = <String>{};
    if (r.role == Role.manager) {
      for (final pid in r.propertyIds) {
        if (db.one('SELECT 1 FROM properties WHERE id = ?', [pid]) == null) throw ApiError.notFound('Property');
        props.add(pid);
      }
    }
    String? tenantId;
    if (r.role == Role.tenant) {
      tenantId = r.tenantId;
      if (tenantId == null) throw ApiError.badRequest('Select the tenant record for this login');
      if (db.one('SELECT 1 FROM tenants WHERE id = ?', [tenantId]) == null) throw ApiError.notFound('Tenant');
      final other = db.one('SELECT username FROM users WHERE tenant_id = ? AND id <> ?', [tenantId, userId]);
      if (other != null) throw ApiError.conflict('This tenant already has a login (${other['username']})');
    }
    db.execute('UPDATE users SET name = ?, username = ?, email = ?, mobile = ?, role = ?, tenant_id = ?, updated_at = ? '
        'WHERE id = ?', [r.name, r.username, r.email, r.mobile, r.role.api, tenantId, instant(), userId]);
    db.execute('DELETE FROM user_properties WHERE user_id = ?', [userId]);
    for (final pid in props) {
      db.execute('INSERT INTO user_properties (user_id, property_id) VALUES (?, ?)', [userId, pid]);
    }
  }

  Future<Object?> _create(Req req) async {
    final r = await _read(req);
    AuthApi.validatePassword(r.password);
    final id = newId();
    db.transaction(() {
      final now = instant();
      // A placeholder row first, so _apply can run its checks against the same user id.
      db.execute(
          'INSERT INTO users (id, org_id, name, username, password_hash, role, status, must_change_password, created_at, updated_at) '
          "VALUES (?, ?, ?, ?, ?, ?, 'ACTIVE', 1, ?, ?)",
          [id, req.user.orgId, r.name, '~new~$id', Passwords.hash(r.password!), r.role.api, now, now]);
      _apply(id, null, r);
      audit.log(req.user, 'Created User', 'User', r.username, r.role.api);
    });
    return Reply.created(view(_load(id)));
  }

  /// Creates a tenant's portal login (used by tenant registration).
  Row createTenantLogin(AuthUser by, String tenantId, String name, String? email, String? mobile, String username,
      String password) {
    AuthApi.validatePassword(password);
    final id = newId();
    final now = instant();
    db.execute(
        'INSERT INTO users (id, org_id, name, username, password_hash, role, status, must_change_password, created_at, updated_at) '
        "VALUES (?, ?, ?, ?, ?, 'TENANT', 'ACTIVE', 1, ?, ?)",
        [id, by.orgId, name, '~new~$id', Passwords.hash(password), now, now]);
    _apply(id, null, _UserRequest(name: name, username: username, email: blankToNull(email),
        mobile: blankToNull(mobile), role: Role.tenant, tenantId: tenantId));
    audit.log(by, 'Created User', 'User', username, 'Tenant portal login');
    return _load(id);
  }

  Future<Object?> _update(Req req) async {
    final r = await _read(req);
    final id = req.param('id');
    db.transaction(() {
      final u = _load(id);
      if (id == req.user.userId && r.role != Role.admin) {
        throw ApiError.badRequest('You cannot remove your own admin role');
      }
      _apply(id, u, r);
      audit.log(req.user, 'Updated User', 'User', r.username, r.role.api);
    });
    return view(_load(id));
  }

  Future<Object?> _setStatus(Req req) async {
    final body = await req.json();
    (Check(body)..notNull('status')).done();
    final status = body['status'];
    if (status is! String || !const {'ACTIVE', 'INACTIVE', 'LOCKED', 'BLOCKED'}.contains(status)) {
      throw ApiError.badRequest('Malformed request');
    }
    final id = req.param('id');
    db.transaction(() {
      final u = _load(id);
      if (id == req.user.userId && status != 'ACTIVE') throw ApiError.badRequest('You cannot deactivate yourself');
      if (status == 'BLOCKED' || u['status'] == 'BLOCKED') {
        throw ApiError.badRequest('Use block / unblock for blocked users');
      }
      db.execute(
          'UPDATE users SET status = ?, failed_attempts = CASE WHEN ? THEN 0 ELSE failed_attempts END, updated_at = ? '
          'WHERE id = ?', [status, status == 'ACTIVE' ? 1 : 0, instant(), id]);
      if (status != 'ACTIVE') auth.revokeAllFor(id);
      audit.log(req.user, 'User ${status.toLowerCase()}', 'User', u['username'] as String, null);
    });
    return view(_load(id));
  }

  /// Signs the user out everywhere at once; they cannot sign in until unblocked.
  Future<Object?> _block(Req req) async {
    final body = await req.json();
    final c = Check(body)
      ..notBlank('reason')
      ..size('reason', max: 500);
    c.done();
    final reason = c.text('reason')!.trim();
    final id = req.param('id');
    db.transaction(() {
      final u = _load(id);
      if (id == req.user.userId) throw ApiError.badRequest('You cannot block yourself');
      db.execute(
          "UPDATE users SET status = 'BLOCKED', blocked_reason = ?, blocked_by = ?, blocked_at = ?, updated_at = ? "
          'WHERE id = ?', [reason, req.user.name, instant(), instant(), id]);
      auth.revokeAllFor(id);
      audit.log(req.user, 'Blocked User', 'User', u['username'] as String, reason);
    });
    return view(_load(id));
  }

  Future<Object?> _unblock(Req req) async {
    final id = req.param('id');
    db.transaction(() {
      final u = _load(id);
      if (u['status'] != 'BLOCKED') throw ApiError.badRequest('This user is not blocked');
      db.execute(
          "UPDATE users SET status = 'ACTIVE', failed_attempts = 0, blocked_reason = NULL, blocked_by = NULL, "
          'blocked_at = NULL, updated_at = ? WHERE id = ?', [instant(), id]);
      audit.log(req.user, 'Unblocked User', 'User', u['username'] as String, null);
    });
    return view(_load(id));
  }

  /// A temporary password the user must change at the next sign-in.
  Future<Object?> _resetPassword(Req req) async {
    final id = req.param('id');
    final temp = AuthApi.temporaryPassword();
    final u = db.transaction(() {
      final u = _load(id);
      db.execute(
          'UPDATE users SET password_hash = ?, must_change_password = 1, failed_attempts = 0, '
          "status = CASE WHEN status = 'LOCKED' THEN 'ACTIVE' ELSE status END, updated_at = ? WHERE id = ?",
          [Passwords.hash(temp), instant(), id]);
      audit.log(req.user, 'Reset Password', 'User', u['username'] as String, null);
      return u;
    });
    return {'username': u['username'], 'temporaryPassword': temp};
  }
}

class _UserRequest {
  const _UserRequest({
    required this.name,
    required this.username,
    required this.email,
    required this.mobile,
    required this.role,
    this.propertyIds = const {},
    this.tenantId,
    this.password,
  });

  final String name;
  final String username;
  final String? email;
  final String? mobile;
  final Role role;
  final Set<String> propertyIds;
  final String? tenantId;
  final String? password;
}
