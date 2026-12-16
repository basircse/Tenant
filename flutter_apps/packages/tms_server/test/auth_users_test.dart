import 'package:test/test.dart';

import 'support.dart';

void main() {
  setUpAll(useSystemSqlite);

  late TestServer t;
  setUp(() => t = TestServer());
  tearDown(() => t.server.close());

  group('first-run setup', () {
    test('creates the business once, then refuses', () async {
      final before = await t.post('/api/auth/login', {'identifier': 'owner', 'password': 'Owner1234'});
      expect(before.status, 401);
      expect(before.json['detail'], contains('not set up yet'));

      await t.setUp();
      final again = await t.post('/api/auth/signup', {
        'organizationName': 'Other',
        'name': 'X',
        'username': 'other',
        'password': 'Other1234',
        'mobile': '01711000001',
      });
      expect(again.status, 403);
    });

    test('validates fields like the cloud server', () async {
      final r = await t.post('/api/auth/signup', {'username': 'a b', 'mobile': '12', 'password': 'x'});
      expect(r.status, 400);
      expect(r.json['detail'], 'Validation failed');
      expect(r.json['errors'], containsPair('username', 'letters, digits, dot, dash or underscore only'));
      final short = await t.post('/api/auth/signup', {'username': 'ab'});
      expect(short.json['errors'], containsPair('username', 'size must be between 3 and 60'));
      expect(r.json['errors'], containsPair('mobile', 'invalid mobile number'));
      expect(r.json['errors'], containsPair('organizationName', 'must not be blank'));
    });
  });

  group('sign-in', () {
    setUp(() => t.setUp());

    test('returns tokens and the profile', () async {
      final r = await t.login('OWNER', 'Owner1234');
      expect(r['expiresIn'], 900);
      expect(r['refreshToken'], isNotEmpty);
      expect(r['user'], containsPair('role', 'ADMIN'));
      expect(r['user'], containsPair('orgName', 'Rahman Properties'));
      expect(r['user'], containsPair('licenseState', 'ACTIVE'));
      expect((r['user'] as Map).containsKey('tenantId'), isFalse, reason: 'nulls are left out');

      final me = await t.get('/api/auth/me', token: r['accessToken']);
      expect(me.status, 200);
      expect(me.json['username'], 'owner');
      expect((await t.get('/api/auth/me')).status, 401);
    });

    test('mobile number works as the identifier', () async {
      expect((await t.login('01711000000', 'Owner1234'))['user']['username'], 'owner');
    });

    test('locks the account after five wrong passwords', () async {
      for (var left = 4; left >= 1; left--) {
        final r = await t.post('/api/auth/login', {'identifier': 'owner', 'password': 'wrong'});
        expect(r.json['detail'], 'Invalid credentials ($left attempts left)');
      }
      final fifth = await t.post('/api/auth/login', {'identifier': 'owner', 'password': 'wrong'});
      expect(fifth.json['detail'], 'Account locked after too many failed attempts.');
      final correct = await t.post('/api/auth/login', {'identifier': 'owner', 'password': 'Owner1234'});
      expect(correct.status, 401);
      expect(correct.json['detail'], contains('locked'));
    });

    test('refresh tokens work once', () async {
      final first = await t.login('owner', 'Owner1234');
      final second = await t.post('/api/auth/refresh', {'refreshToken': first['refreshToken']});
      expect(second.status, 200);
      expect(second.json['user']['username'], 'owner');
      final reused = await t.post('/api/auth/refresh', {'refreshToken': first['refreshToken']});
      expect(reused.status, 401);
      expect(reused.json['detail'], 'Session expired. Please log in again.');
    });

    test('logout ends the session', () async {
      final s = await t.login('owner', 'Owner1234');
      expect((await t.post('/api/auth/logout', {'refreshToken': s['refreshToken']})).status, 204);
      expect((await t.post('/api/auth/refresh', {'refreshToken': s['refreshToken']})).status, 401);
    });

    test('changing the password signs out other sessions', () async {
      final a = await t.login('owner', 'Owner1234');
      final b = await t.login('owner', 'Owner1234');
      final wrong = await t.post('/api/auth/change-password',
          {'currentPassword': 'nope', 'newPassword': 'Newpass123'}, token: a['accessToken']);
      expect(wrong.json['detail'], 'Current password is incorrect');
      final ok = await t.post('/api/auth/change-password',
          {'currentPassword': 'Owner1234', 'newPassword': 'Newpass123'}, token: a['accessToken']);
      expect(ok.status, 204);
      expect((await t.post('/api/auth/refresh', {'refreshToken': b['refreshToken']})).status, 401);
      await t.login('owner', 'Newpass123');
    });
  });

  group('users', () {
    late String admin;
    setUp(() async {
      await t.setUp();
      admin = await t.token('owner', 'Owner1234');
    });

    Future<Res> createManager([String username = 'karim']) => t.post('/api/users', {
          'name': 'Karim',
          'username': username,
          'mobile': '01811000000',
          'role': 'MANAGER',
          'password': 'Karim1234',
        }, token: admin);

    test('admin creates a manager who must change the password', () async {
      final r = await createManager();
      expect(r.status, 201);
      expect(r.json['role'], 'MANAGER');
      expect(r.json['mustChangePassword'], isTrue);
      expect(r.json['propertyIds'], isEmpty);
      final s = await t.login('karim', 'Karim1234');
      expect(s['user']['mustChangePassword'], isTrue);

      final list = await t.get('/api/users', token: admin);
      expect([for (final u in list.body) u['username']], ['owner', 'karim']);
    });

    test('usernames are unique regardless of case', () async {
      await createManager();
      final dup = await createManager('KARIM');
      expect(dup.status, 409);
      expect(dup.json['detail'], 'Username "KARIM" is already taken');
    });

    test('managers cannot manage users', () async {
      await createManager();
      final manager = await t.token('karim', 'Karim1234');
      expect((await t.get('/api/users', token: manager)).status, 403);
    });

    test('blocking signs the user out at once and explains why', () async {
      final id = (await createManager()).json['id'];
      final manager = await t.login('karim', 'Karim1234');

      final noReason = await t.post('/api/users/$id/block', {'reason': ' '}, token: admin);
      expect(noReason.json['errors'], containsPair('reason', 'must not be blank'));
      final blocked = await t.post('/api/users/$id/block', {'reason': 'Left the job'}, token: admin);
      expect(blocked.json['status'], 'BLOCKED');
      expect(blocked.json['blockedBy'], 'Abdur Rahman');

      final call = await t.get('/api/auth/me', token: manager['accessToken']);
      expect(call.status, 403);
      expect(call.json['code'], 'ACCOUNT_BLOCKED');
      expect(call.json['detail'], 'Your account has been blocked by your administrator. Reason: Left the job');
      expect((await t.post('/api/auth/refresh', {'refreshToken': manager['refreshToken']})).status, 401);

      final wrongPassword = await t.post('/api/auth/login', {'identifier': 'karim', 'password': 'x'});
      expect(wrongPassword.json['detail'], 'Invalid credentials');
      final rightPassword = await t.post('/api/auth/login', {'identifier': 'karim', 'password': 'Karim1234'});
      expect(rightPassword.json['code'], 'ACCOUNT_BLOCKED');

      expect((await t.post('/api/users/$id/unblock', {}, token: admin)).json['status'], 'ACTIVE');
      await t.login('karim', 'Karim1234');
    });

    test('an admin cannot block or demote themselves', () async {
      final me = (await t.get('/api/auth/me', token: admin)).json['userId'];
      expect((await t.post('/api/users/$me/block', {'reason': 'x'}, token: admin)).json['detail'],
          'You cannot block yourself');
      final demote = await t.put('/api/users/$me',
          {'name': 'Abdur Rahman', 'username': 'owner', 'role': 'MANAGER'}, token: admin);
      expect(demote.json['detail'], 'You cannot remove your own admin role');
    });

    test('reset password gives a temporary one', () async {
      final id = (await createManager()).json['id'];
      final r = await t.post('/api/users/$id/reset-password', {}, token: admin);
      expect(r.json['username'], 'karim');
      await t.login('karim', r.json['temporaryPassword']);
    });

    test('settings are updated by the admin', () async {
      final r = await t.put('/api/org', {
        'name': 'Rahman Estates',
        'currency': 'Tk',
        'expiryAlertDays': 45,
        'autoGenerateRent': false,
      }, token: admin);
      expect(r.status, 200);
      expect(r.json['name'], 'Rahman Estates');
      expect(r.json['autoGenerateRent'], isFalse);
      expect((await t.get('/api/auth/me', token: admin)).json['currency'], 'Tk');
    });
  });
}
