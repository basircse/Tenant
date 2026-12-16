import 'package:archive/archive.dart';
import 'package:test/test.dart';
import 'package:tms_server/src/common/dates.dart';
import 'package:tms_server/src/util.dart';

import 'support.dart';

final _jpeg = [0xFF, 0xD8, 0xFF, 0xE0, 1, 2, 3];

void main() {
  setUpAll(useSystemSqlite);

  late TestServer t;
  late String admin;
  late Map<String, dynamic> property, unit, tenant, agreement;

  setUp(() async {
    businessOffset = const Duration(hours: 6);
    clock = () => DateTime.utc(2026, 12, 5, 6);
    t = TestServer();
    await t.setUp();
    admin = await t.token('owner', 'Owner1234');
    property = (await t.post('/api/properties',
            {'name': 'Green View', 'type': 'APARTMENT', 'address': 'Road 5', 'city': 'Dhaka', 'floors': 6}, token: admin))
        .json['property'];
    unit = (await t.post('/api/properties/${property['id']}/units',
            {'floor': '2', 'unitNo': 'A-1', 'monthlyRent': 15000}, token: admin))
        .json;
    tenant = (await t.post('/api/tenants', {
      'name': 'Rahim',
      'mobile': '01711111111',
      'nid': 'NID1',
      'login': {'username': 'rahim', 'password': 'Rahim1234'},
    }, token: admin))
        .json['tenant'];
    agreement = (await t.post('/api/agreements', {
      'tenantId': tenant['id'],
      'unitId': unit['id'],
      'startDate': '2026-12-01',
      'endDate': '2027-11-30',
      'dueDay': 10,
      'activate': true,
    }, token: admin))
        .json;
  });
  tearDown(() => t.server.close());
  tearDownAll(() {
    clock = () => DateTime.now().toUtc();
    businessOffset = DateTime.now().timeZoneOffset;
  });

  test('expenses: general ones are for administrators only', () async {
    final created = await t.post('/api/expenses',
        {'propertyId': property['id'], 'category': 'Utility', 'amount': 1500, 'description': ''}, token: admin);
    expect(created.status, 201);
    expect(created.json['propertyName'], 'Green View');
    expect(created.json['expenseDate'], '2026-12-05');
    await t.post('/api/expenses', {'propertyId': null, 'category': 'Tax', 'amount': 500}, token: admin);

    await t.post('/api/users', {
      'name': 'Karim',
      'username': 'karim',
      'role': 'MANAGER',
      'password': 'Karim1234',
      'propertyIds': [property['id']],
    }, token: admin);
    final manager = await t.token('karim', 'Karim1234');
    final general = await t.post('/api/expenses', {'category': 'Tax', 'amount': 1}, token: manager);
    expect(general.json['detail'], 'Only administrators manage general expenses');
    final seen = (await t.get('/api/expenses', token: manager)).json;
    expect(seen['items'], hasLength(1), reason: 'managers do not see general expenses');
    expect((await t.get('/api/expenses', token: admin)).json['total'], 2000);

    final log = (await t.get('/api/audit?q=utility', token: admin)).body as List;
    expect(log.single['details'], 'Utility 1500.00');
  });

  test('maintenance: tenant reports, staff assigns and progresses it', () async {
    final tenantToken = await t.token('rahim', 'Rahim1234');
    final created = await t.post('/api/me/maintenance',
        {'title': 'Leaking tap', 'type': 'PLUMBING', 'priority': 'HIGH', 'description': 'Kitchen tap'}, token: tenantToken);
    expect(created.status, 201, reason: '$created');
    expect(created.json['code'], 'MR-1001');
    expect(created.json['history'], hasLength(1));
    final id = created.json['id'];

    final photo = await t.upload('/api/me/maintenance/$id/attachment', _jpeg, 'tap.jpg', token: tenantToken);
    expect(photo.json['hasAttachment'], isTrue);
    expect(photo.json['attachmentType'], 'image/jpeg');
    final file = await t.raw('/api/maintenance/$id/attachment', token: admin);
    expect(file.headers['content-disposition'], 'attachment; filename="tap.jpg"');

    final early = await t.post('/api/maintenance/$id/status', {'status': 'IN_PROGRESS'}, token: admin);
    expect(early.json['detail'], 'Assign the request to someone first');
    final assigned = await t.post('/api/maintenance/$id/assign', {'assignedTo': 'Plumber Ali'}, token: admin);
    expect(assigned.json['status'], 'ASSIGNED');
    final done = await t.post('/api/maintenance/$id/status', {'status': 'COMPLETED', 'note': 'Fixed'}, token: admin);
    expect(done.json['status'], 'COMPLETED');
    expect([for (final h in done.json['history']) h['status']], ['OPEN', 'ASSIGNED', 'COMPLETED']);
    final back = await t.post('/api/maintenance/$id/status', {'status': 'IN_PROGRESS'}, token: admin);
    expect(back.json['detail'], 'Status can only move forward');

    // Staff were told about the request; the tenant about each change.
    final staffInbox = (await t.get('/api/notifications', token: admin)).json;
    expect([for (final n in staffInbox['items']) n['body']], contains('MR-1001: Leaking tap (high)'));
    final inbox = (await t.get('/api/notifications', token: tenantToken)).json;
    expect([for (final n in inbox['items']) n['body']], contains('MR-1001 "Leaking tap" is now completed.'));
    expect(inbox['unread'], greaterThan(0));
    expect((await t.post('/api/notifications/read-all', {}, token: tenantToken)).status, 204);
    expect((await t.get('/api/notifications', token: tenantToken)).json['unread'], 0);
  });

  test('tenant portal shows only the tenant\'s own records', () async {
    await t.post('/api/rents/generate', {'month': '2026-12'}, token: admin);
    final invoice = ((await t.get('/api/rents', token: admin)).json['items'] as List).single;
    final paid = await t.post('/api/payments', {'invoiceId': invoice['id'], 'amount': 5000, 'method': 'CASH'}, token: admin);
    expect(paid.status, 201);

    final me = await t.token('rahim', 'Rahim1234');
    final home = (await t.get('/api/me/home', token: me)).json;
    expect(home['tenant']['name'], 'Rahim');
    expect(home['currentAgreement']['code'], agreement['code']);
    expect(home['outstanding'], 10000);
    expect(home['nextDue']['dueDate'], '2026-12-10');
    expect(home['openMaintenance'], 0);

    final payments = (await t.get('/api/me/payments', token: me)).json;
    final payment = (payments['items'] as List).single;
    final receipt = await t.get('/api/me/payments/${payment['id']}/receipt', token: me);
    expect(receipt.json['receiptNo'], 'RCPT-000001');
    final pdf = await t.raw('/api/me/payments/${payment['id']}/receipt.pdf', token: me);
    expect(pdf.statusCode, 200);

    expect((await t.get('/api/properties', token: me)).status, 403, reason: 'staff screens are closed to tenants');
    expect((await t.get('/api/me/home', token: admin)).status, 403);
    expect((await t.get('/api/me/payments/not-mine/receipt', token: me)).json['detail'], 'Payment not found');
  });

  test('reports: JSON, Excel and PDF', () async {
    await t.post('/api/rents/generate', {'month': '2026-12'}, token: admin);
    final invoice = ((await t.get('/api/rents', token: admin)).json['items'] as List).single;
    await t.post('/api/payments',
        {'invoiceId': invoice['id'], 'amount': 6000, 'method': 'BKASH', 'referenceNo': 'TX1'}, token: admin);
    await t.post('/api/expenses', {'propertyId': property['id'], 'category': 'Utility', 'amount': 1000}, token: admin);

    expect((await t.get('/api/reports', token: admin)).body, hasLength(7));

    final collections = (await t.get('/api/reports/collections', token: admin)).json;
    expect(collections['subtitle'], 'Dec 2026');
    expect(collections['rows'].single['method'], 'Bkash');
    expect(collections['rows'].single['month'], 'Dec 2026');
    expect(collections['totals'], {'date': 'Total (1 payments)', 'amount': 6000});
    expect(collections['summary'].single, {'label': 'Bkash', 'value': 6000, 'type': 'money'});

    final pl = (await t.get('/api/reports/profit-loss', token: admin)).json;
    expect(pl['rows'].single, {'property': 'Green View', 'collected': 6000, 'expenses': 1000, 'net': 5000, 'margin': 83.3});

    final roll = (await t.get('/api/reports/rent-roll', token: admin)).json;
    expect(roll['subtitle'], 'As of 5 Dec 2026');
    expect(roll['rows'].single['tenant'], 'Rahim');
    expect(roll['rows'].single['outstanding'], 9000);

    final xlsx = await t.raw('/api/reports/dues?format=xlsx', token: admin);
    expect(xlsx.headers['content-disposition'], 'attachment; filename="dues-2026-12-05.xlsx"');
    final zip = ZipDecoder().decodeBytes(await xlsx.read().expand((b) => b).toList());
    final sheet = String.fromCharCodes(zip.findFile('xl/worksheets/sheet1.xml')!.content);
    expect(sheet, contains('Outstanding Dues'));
    expect(sheet, contains('INV-1'));

    final pdf = await t.raw('/api/reports/tenants?format=pdf', token: admin);
    expect(pdf.headers['content-type'], 'application/pdf');

    final unknown = await t.get('/api/reports/nope', token: admin);
    expect(unknown.status, 404);
    expect(unknown.json['code'], 'REPORT_TYPE');
    expect((await t.get('/api/reports/dues?format=csv', token: admin)).json['detail'], 'format must be json, xlsx or pdf');
    final backwards = await t.get('/api/reports/expenses?from=2026-12-05&to=2026-12-01', token: admin);
    expect(backwards.json['detail'], "'to' must not be before 'from'");
  });

  test('the daily job bills the month and chases late rent', () async {
    t.server.jobs.runOnce();
    final rents = (await t.get('/api/rents', token: admin)).json['items'] as List;
    expect(rents.single['billingMonth'], '2026-12-01');

    clock = () => DateTime.utc(2026, 12, 12, 6);
    admin = await t.token('owner', 'Owner1234');
    t.server.jobs.runOnce();
    t.server.jobs.runOnce();
    expect(((await t.get('/api/rents', token: admin)).json['items'] as List).single['status'], 'OVERDUE');
    final me = await t.token('rahim', 'Rahim1234');
    final overdue = [
      for (final n in (await t.get('/api/notifications', token: me)).json['items'])
        if (n['title'] == 'Payment overdue') n,
    ];
    expect(overdue, hasLength(1), reason: 'reminders are sent once');
  });

  test('app release checks and push stubs', () async {
    expect((await t.get('/api/app/releases/admin')).json, {'app': 'admin'});
    expect((await t.get('/api/app/releases/other')).status, 404);
    final push = await t.post('/api/push/token', {'token': 'abc'}, token: admin);
    expect(push.json['app'], 'ADMIN');
  });
}
