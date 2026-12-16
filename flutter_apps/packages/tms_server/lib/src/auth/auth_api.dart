import 'package:shelf/shelf.dart';

import '../common/activity.dart';
import '../db/database.dart';
import '../http/api_error.dart';
import '../http/router.dart';
import '../http/validate.dart';
import '../util.dart';
import 'auth_user.dart';
import 'crypto.dart';

/// Sign-in, token refresh, sign-out, first-run setup and password changes (`/api/auth`).
///
/// Ported from the cloud server's AuthService. Differences: no vendor approval or device limits;
/// "sign-up" is the one-time setup of the phone's business and is refused once it exists.
class AuthApi {
  AuthApi(this.db, this.audit, this.notifications, this.jwt);

  final Db db;
  final Audit audit;
  final Notifications notifications;
  final Jwt jwt;

  static const maxFailedLogins = 5;
  static const accessTtl = Duration(minutes: 15);
  static const refreshTtl = Duration(days: 30);
  static const _invalid = 'Invalid credentials';

  static const usernamePattern = r'[A-Za-z0-9._-]+';
  static const usernameMessage = 'letters, digits, dot, dash or underscore only';
  static const mobilePattern = r'\+?\d{10,14}';

  void register(Router r) {
    r.post('/api/auth/login', Access.public, _login);
    r.post('/api/auth/refresh', Access.public, _refresh);
    r.post('/api/auth/logout', Access.public, _logout);
    r.post('/api/auth/signup', Access.public, _signup);
    r.post('/api/auth/forgot-password', Access.public, _forgotPassword);
    r.get('/api/auth/me', Access.user, (req) => me(req.user.userId));
    r.post('/api/auth/change-password', Access.user, _changePassword);
  }

  // ---------------------------------------------------------------- Per-request check

  /// The caller of a request, or null without a valid access token. Like the cloud server's
  /// AccountStatusFilter, a user blocked or deactivated since the token was issued is refused at once.
  AuthUser? authenticate(Request request) {
    final header = request.headers['authorization'];
    if (header == null || !header.startsWith('Bearer ')) return null;
    final claims = jwt.verify(header.substring(7).trim());
    if (claims == null) return null;
    final user = AuthUser(
      userId: claims['sub'] as String,
      orgId: claims['org'] as String,
      role: Role.parse(claims['role'] as String),
      name: claims['name'] as String,
      tenantId: claims['tid'] as String?,
    );
    final row = db.one('SELECT status, blocked_reason FROM users WHERE id = ?', [user.userId]);
    if (row == null) throw ApiError.unauthorized('This account no longer exists.', code: 'ACCOUNT_INACTIVE');
    if (row['status'] == 'BLOCKED') throw blocked(row['blocked_reason'] as String?);
    if (row['status'] != 'ACTIVE') {
      throw ApiError.unauthorized('Your account is not active. Contact the administrator.', code: 'ACCOUNT_INACTIVE');
    }
    return user;
  }

  static ApiError blocked(String? reason) => ApiError.forbidden(
      'Your account has been blocked by your administrator.${reason == null ? '' : ' Reason: $reason'}',
      code: 'ACCOUNT_BLOCKED');

  // ---------------------------------------------------------------- Login

  Future<Object?> _login(Req req) async {
    final body = await req.json();
    final c = Check(body)
      ..notBlank('identifier')
      ..notBlank('password');
    c.done();
    final identifier = c.text('identifier')!.trim();
    final password = c.text('password')!;

    if (db.one('SELECT 1 FROM organizations') == null) {
      throw ApiError.unauthorized('This server is not set up yet. Tap "Register your business" first.');
    }
    final found = _findForLogin(identifier);
    if (found == null) throw ApiError.unauthorized(_invalid);

    final id = found['id'] as String;
    final failure = db.transaction(() {
      final u = db.one('SELECT * FROM users WHERE id = ?', [id])!;
      switch (u['status']) {
        case 'LOCKED':
          return ApiError.unauthorized('Account locked after too many failed attempts. Contact the administrator.');
        case 'INACTIVE':
          return ApiError.unauthorized('Account is inactive. Contact the administrator.');
        case 'BLOCKED':
          // The reason is only shown to someone who knows the password, and wrong guesses
          // must not turn the block into an automatic lock.
          return Passwords.matches(password, u['password_hash'] as String)
              ? blocked(u['blocked_reason'] as String?)
              : ApiError.unauthorized(_invalid);
      }
      if (!Passwords.matches(password, u['password_hash'] as String)) {
        final attempts = (u['failed_attempts'] as int) + 1;
        if (attempts >= maxFailedLogins) {
          db.execute("UPDATE users SET failed_attempts = ?, status = 'LOCKED', updated_at = ? WHERE id = ?",
              [attempts, instant(), id]);
          audit.logAs(u['org_id'] as String, id, u['name'] as String, 'Account Locked', 'User',
              u['username'] as String, null);
          return ApiError.unauthorized('Account locked after too many failed attempts.');
        }
        db.execute('UPDATE users SET failed_attempts = ?, updated_at = ? WHERE id = ?', [attempts, instant(), id]);
        return ApiError.unauthorized('$_invalid (${maxFailedLogins - attempts} attempts left)');
      }
      db.execute('UPDATE users SET failed_attempts = 0 WHERE id = ?', [id]);
      audit.logAs(u['org_id'] as String, id, u['name'] as String, 'Login', 'User', u['username'] as String, null);
      return null;
    });
    if (failure != null) throw failure;
    return db.transaction(() => _issue(id, c.text('deviceKey')));
  }

  /// Username first; email or mobile only when exactly one account matches.
  Row? _findForLogin(String identifier) {
    final byUsername = db.one('SELECT * FROM users WHERE username = ?', [identifier]);
    if (byUsername != null) return byUsername;
    final isEmail = identifier.contains('@');
    final matches = db.query('SELECT * FROM users WHERE ${isEmail ? 'email' : 'mobile'} = ?', [identifier]);
    if (matches.length > 1) {
      throw ApiError.unauthorized(
          'Several accounts use this ${isEmail ? 'email' : 'mobile'}. Please log in with your username.');
    }
    return matches.isEmpty ? null : matches.first;
  }

  // ---------------------------------------------------------------- Refresh / logout

  Future<Object?> _refresh(Req req) async {
    final body = await req.json();
    (Check(body)..notBlank('refreshToken')).done();
    final hash = sha256Hex(body['refreshToken'] as String);
    return db.transaction(() {
      final token = db.one('SELECT * FROM refresh_tokens WHERE token_hash = ?', [hash]);
      if (token == null || !_usable(token)) throw ApiError.unauthorized('Session expired. Please log in again.');
      final user = db.one('SELECT status, blocked_reason FROM users WHERE id = ?', [token['user_id']]);
      if (user != null && user['status'] == 'BLOCKED') throw blocked(user['blocked_reason'] as String?);
      if (user == null || user['status'] != 'ACTIVE') throw ApiError.unauthorized('Account is not active');
      // Rotation: each refresh token works once.
      db.execute('UPDATE refresh_tokens SET revoked_at = ? WHERE id = ?', [instant(), token['id']]);
      return _issue(token['user_id'] as String, token['device_key'] as String?);
    });
  }

  static bool _usable(Row token) =>
      token['revoked_at'] == null && parseInstant(token['expires_at'] as String).isAfter(clock());

  Future<Object?> _logout(Req req) async {
    final body = await req.json();
    (Check(body)..notBlank('refreshToken')).done();
    db.execute('UPDATE refresh_tokens SET revoked_at = ? WHERE token_hash = ? AND revoked_at IS NULL',
        [instant(), sha256Hex(body['refreshToken'] as String)]);
    return Reply.noContent;
  }

  /// New access + refresh tokens. Call inside a transaction.
  Map<String, Object?> _issue(String userId, String? deviceKey) {
    final u = db.one('SELECT * FROM users WHERE id = ?', [userId])!;
    final now = clock();
    final access = jwt.sign({
      'iss': 'tms',
      'sub': userId,
      'iat': now.millisecondsSinceEpoch ~/ 1000,
      'exp': now.add(accessTtl).millisecondsSinceEpoch ~/ 1000,
      'org': u['org_id'],
      'role': u['role'],
      'name': u['name'],
      'tid': ?u['tenant_id'],
    });
    final refresh = base64UrlNoPad(randomBytes(32));
    db.execute(
        'INSERT INTO refresh_tokens (id, user_id, device_key, token_hash, expires_at, created_at) VALUES (?, ?, ?, ?, ?, ?)',
        [newId(), userId, deviceKey, sha256Hex(refresh), instant(now.add(refreshTtl)), instant(now)]);
    return {
      'accessToken': access,
      'expiresIn': accessTtl.inSeconds,
      'refreshToken': refresh,
      'user': me(userId),
    };
  }

  /// The signed-in user's profile (`/api/auth/me`, and `user` in token responses).
  Map<String, Object?> me(String userId) {
    final u = db.one('SELECT * FROM users WHERE id = ?', [userId])!;
    final org = db.one('SELECT * FROM organizations WHERE id = ?', [u['org_id']])!;
    return {
      'userId': u['id'],
      'name': u['name'],
      'username': u['username'],
      'role': u['role'],
      'orgId': org['id'],
      'orgName': org['name'],
      'orgStatus': 'ACTIVE',
      'licenseState': 'ACTIVE',
      'currency': org['currency'],
      'tenantId': u['tenant_id'],
      'mustChangePassword': u['must_change_password'] == 1,
    };
  }

  // ---------------------------------------------------------------- Passwords

  Future<Object?> _changePassword(Req req) async {
    final body = await req.json();
    final c = Check(body)
      ..notBlank('currentPassword')
      ..notBlank('newPassword');
    c.done();
    final current = c.text('currentPassword')!;
    final next = c.text('newPassword')!;
    db.transaction(() {
      final u = db.one('SELECT * FROM users WHERE id = ?', [req.user.userId])!;
      if (!Passwords.matches(current, u['password_hash'] as String)) {
        throw ApiError.badRequest('Current password is incorrect');
      }
      if (current == next) throw ApiError.badRequest('New password must be different');
      validatePassword(next);
      db.execute('UPDATE users SET password_hash = ?, must_change_password = 0, updated_at = ? WHERE id = ?',
          [Passwords.hash(next), instant(), u['id']]);
      // Sign out other devices.
      revokeAllFor(u['id'] as String);
      audit.log(req.user, 'Password Changed', 'User', u['username'] as String, null);
    });
    return Reply.noContent;
  }

  /// Tells the administrators; never reveals whether the account exists.
  Future<Object?> _forgotPassword(Req req) async {
    final body = await req.json();
    (Check(body)..notBlank('identifier')).done();
    Row? u;
    try {
      u = _findForLogin((body['identifier'] as String).trim());
    } on ApiError {
      return Reply.accepted;
    }
    if (u != null) {
      final user = u;
      db.transaction(() {
        notifications.notifyStaff(null, 'Password reset requested',
            '${user['name']} (${user['username']}) requested a password reset.');
        audit.logAs(user['org_id'] as String, user['id'] as String, user['name'] as String,
            'Password Reset Requested', 'User', user['username'] as String, null);
      });
    }
    return Reply.accepted;
  }

  void revokeAllFor(String userId) => db.execute(
      'UPDATE refresh_tokens SET revoked_at = ? WHERE user_id = ? AND revoked_at IS NULL', [instant(), userId]);

  static void validatePassword(String? password) {
    if (password == null || password.length < 8) {
      throw ApiError.badRequest('Password must be at least 8 characters');
    }
    if (!RegExp('[A-Za-z]').hasMatch(password) || !RegExp(r'\d').hasMatch(password)) {
      throw ApiError.badRequest('Password must contain letters and numbers');
    }
  }

  /// A random temporary password that satisfies the policy.
  static String temporaryPassword() {
    const letters = 'abcdefghjkmnpqrstuvwxyzABCDEFGHJKLMNPQRSTUVWXYZ';
    const digits = '23456789';
    final sb = [for (var i = 0; i < 7; i++) letters[randomInt(letters.length)]];
    for (var i = 0; i < 3; i++) {
      sb.insert(randomInt(sb.length + 1), digits[randomInt(digits.length)]);
    }
    return sb.join();
  }

  // ---------------------------------------------------------------- First-run setup

  /// Creates the phone's one business and its first administrator. Once a business exists
  /// this is refused: further accounts are added by the administrator under Users.
  Future<Object?> _signup(Req req) async {
    final body = await req.json();
    final c = Check(body)
      ..notBlank('organizationName')
      ..size('organizationName', max: 150)
      ..notBlank('name')
      ..size('name', max: 150)
      ..notBlank('username')
      ..size('username', min: 3, max: 60)
      ..pattern('username', usernamePattern, usernameMessage)
      ..notBlank('password')
      ..email('email')
      ..notBlank('mobile')
      ..pattern('mobile', mobilePattern, 'invalid mobile number');
    c.done();
    validatePassword(c.text('password'));
    final orgId = newId();
    db.transaction(() {
      if (db.one('SELECT 1 FROM organizations') != null) {
        throw ApiError.forbidden(
            'This server already has a business. Ask its administrator to create an account for you.');
      }
      final now = instant();
      final name = c.text('name')!.trim();
      final orgName = c.text('organizationName')!.trim();
      final username = c.text('username')!.trim();
      db.execute(
          "INSERT INTO organizations (id, name, contact_name, phone, email, address, status, created_at, updated_at) "
          "VALUES (?, ?, ?, ?, ?, ?, 'ACTIVE', ?, ?)",
          [orgId, orgName, name, c.text('mobile'), blankToNull(c.text('email')), blankToNull(c.text('address')), now, now]);
      final userId = newId();
      db.execute(
          'INSERT INTO users (id, org_id, name, username, email, mobile, password_hash, role, status, created_at, updated_at) '
          "VALUES (?, ?, ?, ?, ?, ?, ?, 'ADMIN', 'ACTIVE', ?, ?)",
          [userId, orgId, name, username, blankToNull(c.text('email')), c.text('mobile'),
            Passwords.hash(c.text('password')!), now, now]);
      audit.logAs(orgId, userId, name, 'Organisation Registered', 'Organization', orgId, orgName);
    });
    return Reply.created({
      'organizationId': orgId,
      'status': 'ACTIVE',
      'message': 'Your business is set up. Sign in with your username and password.',
    });
  }
}
