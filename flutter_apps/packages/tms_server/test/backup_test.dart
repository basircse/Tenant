import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'support.dart';

final _png = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 9, 9];

void main() {
  setUpAll(useSystemSqlite);

  late Directory dir;
  late String dbPath, filesDir;
  late TestServer t;

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('tms-backup-test');
    dbPath = p.join(dir.path, 'tms.db');
    filesDir = p.join(dir.path, 'files');
    t = TestServer.onDisk(dbPath, filesDir);
    await t.setUp();
  });
  tearDown(() async {
    await t.server.close();
    dir.deleteSync(recursive: true);
  });

  Future<String> addProperty(String token, String name) async => (await t.post('/api/properties',
          {'name': name, 'type': 'SHOP', 'address': 'x', 'city': 'Dhaka', 'floors': 1}, token: token))
      .json['property']['id'];

  test('a backup restores the data and the uploaded files', () async {
    var admin = await t.token('owner', 'Owner1234');
    await addProperty(admin, 'Before backup');
    final tenant = (await t.post('/api/tenants', {'name': 'Rahim', 'mobile': '01711111111', 'nid': 'N1'}, token: admin))
        .json['tenant'];
    final doc = await t.upload('/api/tenants/${tenant['id']}/documents/upload', _png, 'nid.png',
        fields: {'name': 'NID', 'docType': 'NID'}, token: admin);

    final backup = await t.raw('/api/server/backup', token: admin);
    expect(backup.headers['content-type'], 'application/zip');
    expect(backup.headers['content-disposition'], startsWith('attachment; filename="tms-backup-'));
    final zip = await backup.read().expand((b) => b).toList();

    await addProperty(admin, 'After backup');

    var restarts = 0;
    t.server.admin.onRestoreStaged = () => restarts++;
    final restored = await t.upload('/api/server/restore', zip, 'backup.zip', token: admin);
    expect(restored.status, 202, reason: '$restored');
    await Future<void>.delayed(const Duration(milliseconds: 700));
    expect(restarts, 1);

    // The host restarts the server: the restore is applied as it opens.
    await t.server.close();
    t.server = TestServer.onDisk(dbPath, filesDir).server;
    admin = await t.token('owner', 'Owner1234');
    final names = [for (final p in (await t.get('/api/properties', token: admin)).body as List) p['name']];
    expect(names, ['Before backup']);
    final file = await t.raw('/api/tenants/${tenant['id']}/documents/${doc.json['id']}/file', token: admin);
    expect(await file.read().expand((b) => b).toList(), _png);
    expect(Directory(p.join(dir.path, 'before-restore')).existsSync(), isTrue, reason: 'the replaced data is kept');
  });

  test('anything but a TMS backup is refused', () async {
    final admin = await t.token('owner', 'Owner1234');
    final bad = await t.upload('/api/server/restore', _png, 'photo.png', token: admin);
    expect(bad.status, 400);
    expect(bad.json['code'], 'BACKUP_INVALID');
  });

  test('a daily backup is kept, and the server reports where it can be reached', () async {
    t.server.admin.dailyBackup();
    t.server.admin.dailyBackup();
    final admin = await t.token('owner', 'Owner1234');
    final info = (await t.get('/api/server/info', token: admin)).json;
    expect(info['backups'], hasLength(1));
    expect(info['lastBackup'], isNotNull);
    expect(info['tailscale'], isA<List>());
    expect(info['local'], isA<List>());
  });

  test('server endpoints are for administrators only', () async {
    final admin = await t.token('owner', 'Owner1234');
    await t.post('/api/users',
        {'name': 'Karim', 'username': 'karim', 'role': 'MANAGER', 'password': 'Karim1234'}, token: admin);
    final manager = await t.token('karim', 'Karim1234');
    expect((await t.get('/api/server/backup', token: manager)).status, 403);
  });
}
