import 'package:test/test.dart';
import 'package:tms_server/src/common/dates.dart';
import 'package:tms_server/src/common/money.dart';
import 'package:tms_server/src/util.dart';

import 'support.dart';

final _png = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 1, 2, 3, 4];

void main() {
  setUpAll(useSystemSqlite);

  late TestServer t;
  late String admin;

  /// Sets the business clock to [y]-[m]-[d] noon in Dhaka.
  void at(int y, int m, int d) {
    businessOffset = const Duration(hours: 6);
    clock = () => DateTime.utc(y, m, d, 6);
  }

  setUp(() async {
    at(2026, 12, 5);
    t = TestServer();
    await t.setUp();
    admin = await t.token('owner', 'Owner1234');
  });
  tearDown(() => t.server.close());

  Future<Map<String, dynamic>> property([String name = 'Green View']) async {
    final r = await t.post('/api/properties',
        {'name': name, 'type': 'APARTMENT', 'address': 'Road 5', 'city': 'Dhaka', 'floors': 6}, token: admin);
    expect(r.status, 201, reason: '$r');
    return r.json['property'];
  }

  Future<Map<String, dynamic>> unit(String propertyId, String no, {num rent = 15000}) async {
    final r = await t.post('/api/properties/$propertyId/units',
        {'floor': '2', 'unitNo': no, 'monthlyRent': rent, 'serviceCharge': 1500}, token: admin);
    expect(r.status, 201, reason: '$r');
    return r.json;
  }

  Future<Map<String, dynamic>> tenant(String name, String mobile, {Map<String, Object?>? login}) async {
    final r = await t.post('/api/tenants',
        {'name': name, 'mobile': mobile, 'nid': 'NID$mobile', 'login': ?login}, token: admin);
    expect(r.status, 201, reason: '$r');
    return r.json['tenant'];
  }

  Future<Map<String, dynamic>> lease(String tenantId, String unitId,
      {String start = '2026-12-01', String end = '2027-11-30', int dueDay = 10}) async {
    final r = await t.post('/api/agreements', {
      'tenantId': tenantId,
      'unitId': unitId,
      'startDate': start,
      'endDate': end,
      'dueDay': dueDay,
      'activate': true,
    }, token: admin);
    expect(r.status, 201, reason: '$r');
    return r.json;
  }

  test('money is exact and formatted like the cloud server', () {
    expect(Money.parse(1.005), 101);
    expect(Money.parse(12000), 1200000);
    expect(Money.parse('99.99'), 9999);
    expect(Money.format(1250050, '৳'), '৳ 12,500.5');
    expect(Money.format(1200000, '৳'), '৳ 12,000');
    expect(Money.fixed(1200000), '12,000.00');
  });

  test('properties and units follow the cloud rules', () async {
    final p = await property();
    expect(p['code'], 'P-1001');
    final u = await unit(p['id'], 'A-1');
    expect(u['code'], 'U-1001');
    expect(u['totalMonthly'], 16500);
    expect(u['status'], 'AVAILABLE');

    final dup = await t.post('/api/properties/${p['id']}/units', {'floor': '2', 'unitNo': 'a-1', 'monthlyRent': 1},
        token: admin);
    expect(dup.status, 409);
    expect(dup.json['detail'], 'Unit a-1 already exists in this property');

    final occupied = await t.post('/api/properties/${p['id']}/units',
        {'floor': '2', 'unitNo': 'A-2', 'monthlyRent': 1, 'status': 'OCCUPIED'}, token: admin);
    expect(occupied.json['detail'], 'A unit becomes Occupied automatically when an agreement is activated');

    final invalid = await t.post('/api/properties', {'name': ' ', 'type': 'APARTMENT'}, token: admin);
    expect(invalid.json['errors'], containsPair('floors', 'must be greater than or equal to 1'));
    expect(invalid.json['errors'], containsPair('name', 'must not be blank'));

    final detail = await t.get('/api/properties/${p['id']}', token: admin);
    expect(detail.json['occupancyPercent'], 0);
    expect(detail.json['units'], hasLength(1));
  });

  test('a tenant moves in, pays rent, and moves out', () async {
    final p = await property();
    final u = await unit(p['id'], 'A-1');
    final tn = await tenant('Rahim', '01711111111', login: {'username': 'rahim', 'password': 'Rahim1234'});
    expect(tn['code'], 'T-10001');
    expect(tn['status'], 'INACTIVE');

    final dupMobile = await t.post('/api/tenants', {'name': 'X', 'mobile': '01711111111', 'nid': 'other'}, token: admin);
    expect(dupMobile.json['detail'], 'Another tenant already uses this mobile number');

    final a = await lease(tn['id'], u['id']);
    expect(a['code'], 'AG-1001');
    expect(a['status'], 'ACTIVE');
    expect(a['totalMonthly'], 16500);
    expect((await t.get('/api/units/${u['id']}', token: admin)).json['status'], 'OCCUPIED');
    expect((await t.get('/api/tenants/${tn['id']}', token: admin)).json['tenant']['status'], 'ACTIVE');

    // Rent for December: once only.
    final gen = await t.post('/api/rents/generate', {'month': '2026-12'}, token: admin);
    expect(gen.json, {'month': '2026-12', 'created': 1});
    expect((await t.post('/api/rents/generate', {'month': '2026-12'}, token: admin)).json['created'], 0);
    final inv = ((await t.get('/api/rents', token: admin)).json['items'] as List).single;
    expect(inv['code'], 'INV-1');
    expect(inv['dueDate'], '2026-12-10');
    expect(inv['totalAmount'], 16500);
    expect(inv['status'], 'PENDING');

    // Payments: limits and the reference rule.
    final tooMuch = await t.post('/api/payments', {'invoiceId': inv['id'], 'amount': 20000, 'method': 'CASH'}, token: admin);
    expect(tooMuch.json['detail'], 'Amount exceeds the outstanding balance (৳ 16,500)');
    final noRef = await t.post('/api/payments', {'invoiceId': inv['id'], 'amount': 100, 'method': 'BKASH'}, token: admin);
    expect(noRef.json['detail'], 'Transaction/reference number is required for BKASH');

    final paid = await t.post('/api/payments', {'invoiceId': inv['id'], 'amount': 10000, 'method': 'CASH'}, token: admin);
    expect(paid.status, 201);
    expect(paid.json['receiptNo'], 'RCPT-000001');
    expect(paid.json['balanceAfter'], 6500);
    expect(paid.json['text'], contains('Amount Paid: ৳ 10,000'));
    var detail = (await t.get('/api/rents/${inv['id']}', token: admin)).json;
    expect(detail['invoice']['status'], 'PARTIALLY_PAID');
    expect(detail['payments'], hasLength(1));

    final payments = (await t.get('/api/payments?includeVoided=true', token: admin)).json;
    final payment = (payments['items'] as List).single;
    expect(payment['code'], 'PAY-1001');
    expect(payment['recordedBy'], 'Abdur Rahman');

    final pdf = await t.raw('/api/payments/${payment['id']}/receipt.pdf', token: admin);
    expect(pdf.headers['content-type'], 'application/pdf');
    expect(pdf.headers['content-disposition'], 'attachment; filename="receipt-RCPT-000001.pdf"');
    expect(String.fromCharCodes((await pdf.read().first).take(5)), '%PDF-');

    // The tenant was told about each step.
    final tenantToken = (await t.login('rahim', 'Rahim1234'))['accessToken'];
    expect(tenantToken, isNotNull);
    final titles = [
      for (final n in t.server.db.query(
          "SELECT title FROM notifications n JOIN users u ON u.id = n.user_id WHERE u.username = 'rahim' ORDER BY n.created_at"))
        n['title'],
    ];
    expect(titles, containsAll(['Agreement activated', 'Rent generated', 'Payment received']));

    // Voiding puts the balance back; a paid-into invoice cannot be cancelled.
    expect((await t.post('/api/rents/${inv['id']}/cancel', {'reason': 'x'}, token: admin)).status, 409);
    final voided = await t.post('/api/payments/${payment['id']}/void', {'reason': 'Typo'}, token: admin);
    expect(voided.json['voided'], isTrue);
    detail = (await t.get('/api/rents/${inv['id']}', token: admin)).json;
    expect(detail['invoice']['status'], 'PENDING');
    expect(detail['invoice']['dueAmount'], 16500);

    // Past the due date the invoice turns overdue.
    at(2026, 12, 12);
    admin = await t.token('owner', 'Owner1234');
    await t.post('/api/rents/generate', {'month': '2026-12'}, token: admin);
    expect((await t.get('/api/rents/${inv['id']}', token: admin)).json['invoice']['status'], 'OVERDUE');

    // Moving out frees the unit.
    final ended = await t.post('/api/agreements/${a['id']}/terminate', {'reason': 'Moved abroad'}, token: admin);
    expect(ended.json['status'], 'TERMINATED');
    expect(ended.json['terminatedOn'], '2026-12-12');
    expect((await t.get('/api/units/${u['id']}', token: admin)).json['status'], 'AVAILABLE');
    expect((await t.get('/api/tenants/${tn['id']}', token: admin)).json['tenant']['status'], 'PREVIOUS');
  });

  test('agreements expire, warn ahead and renew', () async {
    final p = await property();
    final u = await unit(p['id'], 'A-1');
    final tn = await tenant('Karim', '01722222222');
    final a = await lease(tn['id'], u['id'], start: '2026-01-01', end: '2026-12-20');
    expect(a['status'], 'EXPIRING', reason: 'ends within the 30 alert days');
    expect(a['daysRemaining'], 15);

    final other = await tenant('Selim', '01733333333');
    final clash = await t.post('/api/agreements',
        {'tenantId': other['id'], 'unitId': u['id'], 'startDate': '2026-12-01', 'endDate': '2027-12-01', 'activate': true},
        token: admin);
    expect(clash.status, 409);
    expect(clash.json['detail'], 'Unit A-1 already has an active agreement (AG-1001)');

    final early = await t.post('/api/agreements/${a['id']}/renew', {'newEndDate': '2026-12-21'}, token: admin);
    expect(early.json['detail'], 'New end date must be after 21-Dec-2026');
    final renewed = await t.post('/api/agreements/${a['id']}/renew', {'newEndDate': '2027-12-20', 'monthlyRent': 16000},
        token: admin);
    expect(renewed.status, 200);
    expect(renewed.json['code'], 'AG-1002');
    expect(renewed.json['startDate'], '2026-12-21');
    expect(renewed.json['monthlyRent'], 16000);
    expect(renewed.json['renewedFromId'], a['id']);
    expect((await t.get('/api/agreements/${a['id']}', token: admin)).json['status'], 'EXPIRED');

    // A year later the renewed one runs out and the unit is released.
    at(2027, 12, 25);
    admin = await t.token('owner', 'Owner1234');
    await t.post('/api/rents/generate', {'month': '2027-12'}, token: admin);
    t.server.agreements.refreshStatuses();
    expect((await t.get('/api/agreements/${renewed.json['id']}', token: admin)).json['status'], 'EXPIRED');
    expect((await t.get('/api/units/${u['id']}', token: admin)).json['status'], 'AVAILABLE');
  });

  test('managers only see their properties', () async {
    final mine = await property('Mine');
    final theirs = await property('Theirs');
    await t.post('/api/users', {
      'name': 'Karim',
      'username': 'karim',
      'role': 'MANAGER',
      'password': 'Karim1234',
      'propertyIds': [mine['id']],
    }, token: admin);
    final manager = await t.token('karim', 'Karim1234');
    final list = (await t.get('/api/properties', token: manager)).body as List;
    expect([for (final p in list) p['name']], ['Mine']);
    final denied = await t.get('/api/properties/${theirs['id']}', token: manager);
    expect(denied.status, 403);
    expect(denied.json['detail'], 'You are not assigned to this property');
    // A property a manager creates is assigned to them.
    final created = await t.post('/api/properties',
        {'name': 'New', 'type': 'SHOP', 'address': 'x', 'city': 'Dhaka', 'floors': 1}, token: manager);
    expect((await t.get('/api/properties/${created.json['property']['id']}', token: manager)).status, 200);
  });

  test('tenant documents: upload, download, type check, delete', () async {
    final tn = await tenant('Rahim', '01711111111');
    final up = await t.upload('/api/tenants/${tn['id']}/documents/upload', _png, 'nid card.png',
        fields: {'name': 'NID', 'docType': 'NID'}, token: admin);
    expect(up.status, 201, reason: '$up');
    expect(up.json['hasFile'], isTrue);
    expect(up.json['contentType'], 'image/png');
    expect(up.json['reference'], 'nid card.png');

    final file = await t.raw('/api/tenants/${tn['id']}/documents/${up.json['id']}/file', token: admin);
    expect(file.statusCode, 200);
    expect(file.headers['content-disposition'], 'attachment; filename="nid card.png"');
    expect(await file.read().expand((b) => b).toList(), _png);

    final text = await t.upload('/api/tenants/${tn['id']}/documents/upload', 'hello'.codeUnits, 'a.txt',
        fields: {'name': 'Note', 'docType': 'Other'}, token: admin);
    expect(text.json['code'], 'FILE_TYPE');

    expect((await t.delete('/api/tenants/${tn['id']}/documents/${up.json['id']}', token: admin)).status, 204);
    expect((await t.get('/api/tenants/${tn['id']}', token: admin)).json['documents'], isEmpty);
  });

  test('dashboard sums the month', () async {
    final p = await property();
    final u = await unit(p['id'], 'A-1');
    final tn = await tenant('Rahim', '01711111111');
    await lease(tn['id'], u['id']);
    await t.post('/api/rents/generate', {'month': '2026-12'}, token: admin);
    final d = (await t.get('/api/dashboard', token: admin)).json;
    expect(d['occupancyPercent'], 100);
    expect(d['expectedRent'], 16500);
    expect(d['activeTenants'], 1);
    expect(d['trend'], hasLength(6));
  });

  tearDownAll(() {
    clock = () => DateTime.now().toUtc();
    businessOffset = DateTime.now().timeZoneOffset;
  });
}
