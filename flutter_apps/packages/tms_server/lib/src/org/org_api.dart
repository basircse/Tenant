import '../common/activity.dart';
import '../db/database.dart';
import '../http/api_error.dart';
import '../http/router.dart';
import '../http/validate.dart';
import '../util.dart';

/// The business's settings (`/api/org`), plus the cloud-only endpoints the apps still call:
/// licence status (always active on a phone server), devices, app releases and push tokens.
class OrgApi {
  OrgApi(this.db, this.audit);

  final Db db;
  final Audit audit;

  void register(Router r) {
    r.get('/api/org', Access.user, (req) => view());
    r.put('/api/org', Access.admin, _update);

    r.get('/api/license', Access.user, (req) => {
          'state': 'ACTIVE',
          'orgStatus': 'ACTIVE',
          'readOnly': false,
          'unitsUsed': db.scalar('SELECT COUNT(*) FROM units'),
          'devicesUsed': 0,
          'message': 'Active.',
        });
    r.post('/api/license/renewal-request', Access.admin, (req) => Reply.accepted);
    r.get('/api/devices', Access.admin, (req) => const []);
    r.delete('/api/devices/{id}', Access.admin, (req) => Reply.noContent);
    // No update checks: new versions are shared as APKs.
    r.get('/api/app/releases/{app}', Access.public, (req) {
      final app = req.param('app');
      if (app != 'admin' && app != 'tenant') throw ApiError.notFound('App');
      return {'app': app};
    });
    // No push service on a phone: the apps get notifications by polling. Kept as harmless stubs.
    r.post('/api/push/token', Access.user, (req) async {
      final body = await req.json();
      final c = Check(body)
        ..notBlank('token')
        ..size('token', max: 512)
        ..size('platform', max: 30);
      c.done();
      return {'id': newId(), 'app': req.user.isTenant ? 'TENANT' : 'ADMIN', 'platform': c.text('platform')};
    });
    r.delete('/api/push/token', Access.user, (req) => Reply.noContent);
  }

  Map<String, Object?> view() {
    final o = db.one('SELECT * FROM organizations LIMIT 1')!;
    return {
      'id': o['id'],
      'name': o['name'],
      'contactName': o['contact_name'],
      'phone': o['phone'],
      'email': o['email'],
      'address': o['address'],
      'status': 'ACTIVE',
      'currency': o['currency'],
      'expiryAlertDays': o['expiry_alert_days'],
      'autoGenerateRent': o['auto_generate_rent'] == 1,
    };
  }

  Future<Object?> _update(Req req) async {
    final body = await req.json();
    final c = Check(body)
      ..notBlank('name')
      ..size('name', max: 150)
      ..notBlank('currency')
      ..size('currency', max: 10)
      ..range('expiryAlertDays', min: 1, max: 365, missingAs: 0);
    c.done();
    final alertDays = intField(body['expiryAlertDays']);
    db.transaction(() {
      final id = db.scalar('SELECT id FROM organizations LIMIT 1') as String;
      final name = c.text('name')!.trim();
      db.execute(
          'UPDATE organizations SET name = ?, contact_name = ?, phone = ?, email = ?, address = ?, currency = ?, '
          'expiry_alert_days = ?, auto_generate_rent = ?, updated_at = ? WHERE id = ?',
          [name, c.text('contactName'), c.text('phone'), c.text('email'), c.text('address'),
            c.text('currency')!.trim(), alertDays, boolField(body['autoGenerateRent']) ? 1 : 0, instant(), id]);
      audit.log(req.user, 'Updated Settings', 'Organization', id, name);
    });
    return view();
  }
}
