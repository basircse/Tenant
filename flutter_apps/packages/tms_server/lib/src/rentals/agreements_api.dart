import '../auth/auth_user.dart';
import '../common/activity.dart';
import '../common/dates.dart';
import '../common/scope.dart';
import '../db/database.dart';
import '../http/api_error.dart';
import '../http/router.dart';
import '../http/validate.dart';
import '../util.dart';
import 'views.dart';

/// Rental agreements (`/api/agreements`): drafts, move-in, termination, renewal and the daily
/// expiry check.
class AgreementsApi {
  AgreementsApi(this.db, this.audit, this.notifications, this.views);

  final Db db;
  final Audit audit;
  final Notifications notifications;
  final Views views;

  static const _statuses = {'DRAFT', 'ACTIVE', 'EXPIRING', 'EXPIRED', 'TERMINATED'};

  void register(Router r) {
    r.get('/api/agreements', Access.staff, _list);
    r.get('/api/agreements/{id}', Access.staff, (req) => views.agreement(_load(req, req.param('id'))));
    r.post('/api/agreements', Access.staff, _create);
    r.put('/api/agreements/{id}', Access.staff, _update);
    r.post('/api/agreements/{id}/activate', Access.staff, _activate);
    r.post('/api/agreements/{id}/terminate', Access.staff, _terminate);
    r.post('/api/agreements/{id}/renew', Access.staff, _renew);
  }

  Row _load(Req req, String id) {
    final a = db.one('SELECT * FROM agreements WHERE id = ?', [id]) ?? (throw ApiError.notFound('Agreement'));
    Scope(db, req.user).check(a['property_id'] as String);
    return a;
  }

  Row _get(String id) => db.one('SELECT * FROM agreements WHERE id = ?', [id])!;

  Future<Object?> _list(Req req) async {
    final scope = Scope(db, req.user);
    final status = req.query['status'];
    if (status != null && !_statuses.contains(status)) throw ApiError.badRequest('Malformed request');
    final propertyId = req.query['propertyId'];
    final tenantId = req.query['tenantId'];
    final q = (req.query['q'] ?? '').trim().toLowerCase();
    final out = <Map<String, Object?>>[];
    for (final a in db.query('SELECT * FROM agreements')) {
      if (!scope.allows(a['property_id'] as String)) continue;
      if (status != null && a['status'] != status) continue;
      if (propertyId != null && a['property_id'] != propertyId) continue;
      if (tenantId != null && a['tenant_id'] != tenantId) continue;
      final v = views.agreement(a);
      if (q.isNotEmpty &&
          ![v['code'], v['tenantName'], v['unitNo'], v['propertyName']]
              .any((x) => x != null && (x as String).toLowerCase().contains(q))) {
        continue;
      }
      out.add(v);
    }
    bool current(Map<String, Object?> v) => v['status'] == 'ACTIVE' || v['status'] == 'EXPIRING';
    out.sort((a, b) {
      final byCurrent = (current(a) ? 0 : 1) - (current(b) ? 0 : 1);
      return byCurrent != 0 ? byCurrent : (a['endDate'] as String).compareTo(b['endDate'] as String);
    });
    return out;
  }

  /// The validated body of a create or draft update.
  Future<Map<String, Object?>> _read(Req req) async {
    final body = await req.json();
    final c = Check(body)
      ..notNull('tenantId')
      ..notNull('unitId');
    final start = c.date('startDate', required: true);
    final end = c.date('endDate', required: true);
    final rent = c.money('monthlyRent', positive: true);
    final service = c.money('serviceCharge');
    final utility = c.money('utilityCharge');
    final other = c.money('otherCharge');
    final deposit = c.money('securityDeposit');
    final advance = c.money('advanceAmount');
    c.range('dueDay', min: 1, max: 28);
    c.done();
    return {
      'tenantId': c.text('tenantId'),
      'unitId': c.text('unitId'),
      'start': start,
      'end': end,
      'monthly_rent': rent,
      'service_charge': service,
      'utility_charge': utility,
      'other_charge': other,
      'security_deposit': deposit,
      'advance_amount': advance ?? 0,
      'due_day': body['dueDay'] == null ? 5 : intField(body['dueDay']),
      'document_ref': c.text('documentRef'),
      'terms': c.text('terms'),
      'activate': boolField(body['activate']),
    };
  }

  /// Unit (404) → its property in scope (403) → tenant (404); then the date and rent rules.
  /// Charges left out are taken from the unit.
  ({Row unit, Row tenant, Map<String, Object?> values}) _resolve(Req req, Map<String, Object?> f) {
    final unit = db.one('SELECT * FROM units WHERE id = ?', [f['unitId']]) ?? (throw ApiError.notFound('Unit'));
    Scope(db, req.user).check(unit['property_id'] as String);
    final tenant = db.one('SELECT * FROM tenants WHERE id = ?', [f['tenantId']]) ?? (throw ApiError.notFound('Tenant'));
    final start = f['start'] as Day, end = f['end'] as Day;
    if (!end.isAfter(start)) throw ApiError.badRequest('End date must be after start date');
    final rent = f['monthly_rent'] as int? ?? unit['monthly_rent'] as int;
    if (rent <= 0) throw ApiError.badRequest('Monthly rent must be greater than zero');
    return (
      unit: unit,
      tenant: tenant,
      values: {
        'tenant_id': tenant['id'],
        'unit_id': unit['id'],
        'property_id': unit['property_id'],
        'start_date': iso(start),
        'end_date': iso(end),
        'monthly_rent': rent,
        'service_charge': f['service_charge'] ?? unit['service_charge'],
        'utility_charge': f['utility_charge'] ?? unit['utility_charge'],
        'other_charge': f['other_charge'] ?? unit['other_charge'],
        'security_deposit': f['security_deposit'] ?? unit['security_deposit'],
        'advance_amount': f['advance_amount'],
        'due_day': f['due_day'],
        'document_ref': f['document_ref'],
        'terms': f['terms'],
      },
    );
  }

  Future<Object?> _create(Req req) async {
    final f = await _read(req);
    final id = newId();
    db.transaction(() {
      final r = _resolve(req, f);
      final code = nextCode(db, req.user.orgId, 'AG', start: 1001);
      final v = r.values;
      if (f['activate'] == true) {
        _validateActivation(id, v['unit_id'] as String, v['tenant_id'] as String, dayOf(v['end_date'] as String));
      }
      final now = instant();
      db.execute(
          'INSERT INTO agreements (id, org_id, code, tenant_id, unit_id, property_id, start_date, end_date, monthly_rent, '
          'service_charge, utility_charge, other_charge, security_deposit, advance_amount, due_day, document_ref, terms, '
          "status, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 'DRAFT', ?, ?)",
          [id, req.user.orgId, code, v['tenant_id'], v['unit_id'], v['property_id'], v['start_date'], v['end_date'],
            v['monthly_rent'], v['service_charge'], v['utility_charge'], v['other_charge'], v['security_deposit'],
            v['advance_amount'], v['due_day'], v['document_ref'], v['terms'], now, now]);
      audit.log(req.user, 'Created Agreement', 'Agreement', code, '${r.tenant['name']} • ${r.unit['unit_no']}');
      if (f['activate'] == true) _doActivate(req.user, _get(id));
    });
    return Reply.created(views.agreement(_get(id)));
  }

  Future<Object?> _update(Req req) async {
    final f = await _read(req);
    final a = _load(req, req.param('id'));
    if (a['status'] != 'DRAFT') {
      throw ApiError.badRequest('Only draft agreements can be edited. Renew or terminate instead.');
    }
    db.transaction(() {
      final v = _resolve(req, f).values;
      db.execute(
          'UPDATE agreements SET tenant_id = ?, unit_id = ?, property_id = ?, start_date = ?, end_date = ?, '
          'monthly_rent = ?, service_charge = ?, utility_charge = ?, other_charge = ?, security_deposit = ?, '
          'advance_amount = ?, due_day = ?, document_ref = ?, terms = ?, updated_at = ? WHERE id = ?',
          [v['tenant_id'], v['unit_id'], v['property_id'], v['start_date'], v['end_date'], v['monthly_rent'],
            v['service_charge'], v['utility_charge'], v['other_charge'], v['security_deposit'], v['advance_amount'],
            v['due_day'], v['document_ref'], v['terms'], instant(), a['id']]);
      audit.log(req.user, 'Updated Agreement', 'Agreement', a['code'] as String, null);
      if (f['activate'] == true) _activateDraft(req.user, _get(a['id'] as String));
    });
    return views.agreement(_get(a['id'] as String));
  }

  Future<Object?> _activate(Req req) async {
    final a = _load(req, req.param('id'));
    db.transaction(() => _activateDraft(req.user, a));
    return views.agreement(_get(a['id'] as String));
  }

  void _activateDraft(AuthUser user, Row a) {
    if (a['status'] != 'DRAFT') throw ApiError.badRequest('Only draft agreements can be activated');
    _validateActivation(a['id'] as String, a['unit_id'] as String, a['tenant_id'] as String,
        dayOf(a['end_date'] as String));
    _doActivate(user, a);
  }

  void _validateActivation(String id, String unitId, String tenantId, Day end) {
    final unit = db.one('SELECT * FROM units WHERE id = ?', [unitId])!;
    final otherOnUnit = db.one(
        'SELECT code FROM agreements WHERE unit_id = ? AND id <> ? AND $currentAgreement', [unitId, id]);
    if (otherOnUnit != null) {
      throw ApiError.conflict('Unit ${unit['unit_no']} already has an active agreement (${otherOnUnit['code']})');
    }
    final otherOfTenant = db.one(
        'SELECT code FROM agreements WHERE tenant_id = ? AND id <> ? AND $currentAgreement', [tenantId, id]);
    if (otherOfTenant != null) {
      throw ApiError.conflict('Tenant already has an active agreement (${otherOfTenant['code']})');
    }
    if (unit['status'] == 'INACTIVE' || unit['status'] == 'MAINTENANCE') {
      throw ApiError.badRequest(
          'Unit ${unit['unit_no']} is ${(unit['status'] as String).toLowerCase()} and cannot be let');
    }
    final property = db.one('SELECT name, status FROM properties WHERE id = ?', [unit['property_id']])!;
    if (property['status'] == 'INACTIVE') throw ApiError.badRequest('Property ${property['name']} is inactive');
    if (end.isBefore(today())) throw ApiError.badRequest('Agreement end date is in the past');
  }

  /// Agreement active, unit occupied, tenant active; then the expiry check.
  void _doActivate(AuthUser user, Row a) {
    final now = instant();
    db.execute("UPDATE agreements SET status = 'ACTIVE', updated_at = ? WHERE id = ?", [now, a['id']]);
    db.execute("UPDATE units SET status = 'OCCUPIED', updated_at = ? WHERE id = ?", [now, a['unit_id']]);
    db.execute("UPDATE tenants SET status = 'ACTIVE', updated_at = ? WHERE id = ?", [now, a['tenant_id']]);
    final unitNo = views.unitNo(a['unit_id']);
    audit.log(user, 'Activated Agreement', 'Agreement', a['code'] as String,
        '${views.tenantName(a['tenant_id'])} moved into $unitNo');
    notifications.notifyTenant(a['tenant_id'] as String, 'Agreement activated',
        'Your rental agreement ${a['code']} for unit $unitNo is now active.');
    refreshStatuses();
  }

  Future<Object?> _terminate(Req req) async {
    final body = await req.json();
    final c = Check(body)..notBlank('reason');
    final date = c.date('date');
    c.done();
    final reason = c.text('reason')!;
    final a = _load(req, req.param('id'));
    db.transaction(() {
      final status = a['status'];
      if (status != 'DRAFT' && status != 'ACTIVE' && status != 'EXPIRING') {
        throw ApiError.badRequest('Only draft or active agreements can be terminated');
      }
      final on = date ?? today();
      db.execute(
          "UPDATE agreements SET status = 'TERMINATED', terminated_on = ?, termination_reason = ?, updated_at = ? "
          'WHERE id = ?', [iso(on), reason.trim(), instant(), a['id']]);
      if (status != 'DRAFT') release(a);
      audit.log(req.user, 'Terminated Agreement', 'Agreement', a['code'] as String, reason);
      notifications.notifyTenant(a['tenant_id'] as String, 'Agreement terminated',
          'Agreement ${a['code']} was terminated on ${showDay(on)}.');
    });
    return views.agreement(_get(a['id'] as String));
  }

  Future<Object?> _renew(Req req) async {
    final body = await req.json();
    final c = Check(body);
    final newEnd = c.date('newEndDate', required: true);
    final rent = c.money('monthlyRent', positive: true);
    c.done();
    final old = _load(req, req.param('id'));
    final id = newId();
    db.transaction(() {
      if (!const {'ACTIVE', 'EXPIRING', 'EXPIRED'}.contains(old['status'])) {
        throw ApiError.badRequest('Only active, expiring or expired agreements can be renewed');
      }
      if (db.one('SELECT 1 FROM agreements WHERE unit_id = ? AND id <> ? AND $currentAgreement',
              [old['unit_id'], old['id']]) !=
          null) {
        throw ApiError.conflict('The unit has been let to another tenant');
      }
      if (db.one('SELECT 1 FROM agreements WHERE tenant_id = ? AND id <> ? AND $currentAgreement',
              [old['tenant_id'], old['id']]) !=
          null) {
        throw ApiError.conflict('The tenant already has another active agreement');
      }
      final start = addDays(dayOf(old['end_date'] as String), 1);
      if (!newEnd!.isAfter(start)) throw ApiError.badRequest('New end date must be after ${showDay(start)}');
      final now = instant();
      db.execute("UPDATE agreements SET status = 'EXPIRED', updated_at = ? WHERE id = ?", [now, old['id']]);
      final code = nextCode(db, req.user.orgId, 'AG', start: 1001);
      db.execute(
          'INSERT INTO agreements (id, org_id, code, tenant_id, unit_id, property_id, start_date, end_date, monthly_rent, '
          'service_charge, utility_charge, other_charge, security_deposit, advance_amount, due_day, terms, '
          "renewed_from_id, status, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 0, ?, ?, ?, 'ACTIVE', ?, ?)",
          [id, req.user.orgId, code, old['tenant_id'], old['unit_id'], old['property_id'], iso(start), iso(newEnd),
            rent ?? old['monthly_rent'], old['service_charge'], old['utility_charge'], old['other_charge'],
            old['security_deposit'], old['due_day'], old['terms'], old['id'], now, now]);
      db.execute("UPDATE units SET status = 'OCCUPIED', updated_at = ? WHERE id = ?", [now, old['unit_id']]);
      db.execute("UPDATE tenants SET status = 'ACTIVE', updated_at = ? WHERE id = ?", [now, old['tenant_id']]);
      audit.log(req.user, 'Renewed Agreement', 'Agreement', code,
          'Renewed from ${old['code']} until ${showDay(newEnd)}');
      notifications.notifyTenant(old['tenant_id'] as String, 'Agreement renewed',
          'Your agreement was renewed until ${showDay(newEnd)} ($code).');
      refreshStatuses();
    });
    return views.agreement(_get(id));
  }

  /// After an agreement ends: the unit is free again and the tenant becomes a previous tenant,
  /// unless another current agreement still holds them.
  void release(Row a) {
    final now = instant();
    if (db.one('SELECT 1 FROM agreements WHERE unit_id = ? AND $currentAgreement', [a['unit_id']]) == null) {
      db.execute("UPDATE units SET status = 'AVAILABLE', updated_at = ? WHERE id = ?", [now, a['unit_id']]);
    }
    if (db.one('SELECT 1 FROM agreements WHERE tenant_id = ? AND $currentAgreement', [a['tenant_id']]) == null) {
      db.execute("UPDATE tenants SET status = 'PREVIOUS', updated_at = ? WHERE id = ?", [now, a['tenant_id']]);
    }
  }

  /// Marks current agreements expired (and releases them) or expiring soon, with alerts.
  /// Run after activation/renewal and by the daily job.
  void refreshStatuses() {
    final now = today();
    final alertDays = db.scalar('SELECT expiry_alert_days FROM organizations LIMIT 1') as int? ?? 30;
    final alertLimit = addDays(now, alertDays);
    for (final a in db.query('SELECT * FROM agreements WHERE $currentAgreement')) {
      final end = dayOf(a['end_date'] as String);
      final id = a['id'] as String;
      final propertyId = a['property_id'] as String;
      final tenantId = a['tenant_id'] as String;
      final label = '${a['code']} (${views.tenantName(tenantId) ?? '-'}, ${views.unitNo(a['unit_id']) ?? '-'})';
      String status;
      if (end.isBefore(now)) {
        status = 'EXPIRED';
        db.execute("UPDATE agreements SET status = 'EXPIRED', updated_at = ? WHERE id = ?", [instant(), id]);
        release(a);
        audit.log(null, 'Agreement Expired', 'Agreement', a['code'] as String, null);
        notifications.notifyStaff(propertyId, 'Agreement expired', '$label expired on ${showDay(end)}.', 'expired:$id');
        notifications.notifyTenant(
            tenantId, 'Agreement expired', 'Your agreement ${a['code']} expired on ${showDay(end)}.', 'expired:$id');
        continue;
      } else if (!end.isAfter(alertLimit)) {
        status = 'EXPIRING';
        notifications.notifyStaff(propertyId, 'Agreement expiring soon', '$label ends on ${showDay(end)}.', 'expiring:$id');
        notifications.notifyTenant(tenantId, 'Agreement expiring soon',
            'Your agreement ${a['code']} ends on ${showDay(end)}. Contact management to renew.', 'expiring:$id');
      } else {
        status = 'ACTIVE';
      }
      if (status != a['status']) {
        db.execute('UPDATE agreements SET status = ?, updated_at = ? WHERE id = ?', [status, instant(), id]);
      }
    }
  }
}
