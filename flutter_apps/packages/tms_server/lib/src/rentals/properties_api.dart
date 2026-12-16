import '../common/activity.dart';
import '../common/scope.dart';
import '../db/database.dart';
import '../http/api_error.dart';
import '../http/router.dart';
import '../http/validate.dart';
import '../util.dart';
import 'views.dart';

enum PropertyType { residential, commercial, apartment, shop, office, warehouse }

enum UnitStatus { available, occupied, reserved, maintenance, inactive }

/// Properties and their units (`/api/properties`, `/api/units`), for administrators and managers.
class PropertiesApi {
  PropertiesApi(this.db, this.audit, this.views);

  final Db db;
  final Audit audit;
  final Views views;

  void register(Router r) {
    r.get('/api/properties', Access.staff, _list);
    r.get('/api/properties/{id}', Access.staff, (req) => detail(_load(req, req.param('id'))));
    r.post('/api/properties', Access.staff, _create);
    r.put('/api/properties/{id}', Access.staff, _update);
    r.post('/api/properties/{id}/status', Access.staff, _setStatus);
    r.get('/api/properties/{id}/units', Access.staff, (req) {
      final p = _load(req, req.param('id'));
      return [for (final u in views.unitsOf(p['id'] as String)) views.unit(u)];
    });
    r.post('/api/properties/{id}/units', Access.staff, _createUnit);
    r.get('/api/units', Access.staff, _listUnits);
    r.get('/api/units/{id}', Access.staff, (req) => views.unit(_loadUnit(req, req.param('id'))));
    r.put('/api/units/{id}', Access.staff, _updateUnit);
    r.delete('/api/units/{id}', Access.staff, _deleteUnit);
  }

  Row _load(Req req, String id) {
    final p = db.one('SELECT * FROM properties WHERE id = ?', [id]) ?? (throw ApiError.notFound('Property'));
    Scope(db, req.user).check(id);
    return p;
  }

  Row _loadUnit(Req req, String id) {
    final u = db.one('SELECT * FROM units WHERE id = ?', [id]) ?? (throw ApiError.notFound('Unit'));
    Scope(db, req.user).check(u['property_id'] as String);
    return u;
  }

  /// `{property, occupancyPercent, monthlyRentRoll, units}`.
  Map<String, Object?> detail(Row p) {
    final units = views.unitsOf(p['id'] as String);
    final active = units.where((u) => u['status'] != 'INACTIVE').length;
    final occupied = units.where((u) => u['status'] == 'OCCUPIED').length;
    var rentRoll = 0;
    for (final a in db.query('SELECT * FROM agreements WHERE property_id = ? AND $currentAgreement', [p['id']])) {
      rentRoll += Views.chargesTotal(a);
    }
    return {
      'property': views.property(p),
      'occupancyPercent': active == 0 ? 0 : percent(occupied, active),
      'monthlyRentRoll': rentRoll / 100,
      'units': [for (final u in units) views.unit(u)],
    };
  }

  /// `part × 100 / whole`, one decimal, half-up.
  static double percent(int part, int whole) => (part * 1000 / whole).round() / 10;

  Future<Object?> _list(Req req) async {
    final scope = Scope(db, req.user);
    final type = enumField(PropertyType.values, req.query['type']);
    final status = req.query['status'];
    if (status != null && status != 'ACTIVE' && status != 'INACTIVE') throw ApiError.badRequest('Malformed request');
    final q = (req.query['q'] ?? '').trim().toLowerCase();
    return [
      for (final p in db.query('SELECT * FROM properties ORDER BY name COLLATE NOCASE'))
        if (scope.allows(p['id'] as String) &&
            (type == null || p['type'] == type.name.toUpperCase()) &&
            (status == null || p['status'] == status) &&
            (q.isEmpty ||
                [p['name'], p['code'], p['address'], p['city'], p['owner_name']]
                    .any((v) => v != null && (v as String).toLowerCase().contains(q))))
          views.property(p),
    ];
  }

  Future<Map<String, Object?>> _readProperty(Req req) async {
    final body = await req.json();
    final c = Check(body)
      ..notBlank('name')
      ..size('name', max: 150)
      ..notNull('type')
      ..notBlank('address')
      ..notBlank('city')
      ..size('city', max: 100)
      // A Java `int`: missing means 0.
      ..range('floors', min: 1, max: 300, missingAs: 0);
    final floors = intField(body['floors']);
    final type = enumField(PropertyType.values, body['type']);
    c.done();
    return {
      'name': c.text('name')!.trim(),
      'type': type!.name.toUpperCase(),
      'address': c.text('address')!.trim(),
      'city': c.text('city')!.trim(),
      'owner_name': c.text('ownerName'),
      'contact_number': c.text('contactNumber'),
      'floors': floors,
      'description': c.text('description'),
    };
  }

  Future<Object?> _create(Req req) async {
    final f = await _readProperty(req);
    final id = newId();
    db.transaction(() {
      final code = nextCode(db, req.user.orgId, 'P', start: 1001);
      final now = instant();
      db.execute(
          'INSERT INTO properties (id, org_id, code, name, type, address, city, owner_name, contact_number, floors, '
          "description, status, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 'ACTIVE', ?, ?)",
          [id, req.user.orgId, code, f['name'], f['type'], f['address'], f['city'], f['owner_name'],
            f['contact_number'], f['floors'], f['description'], now, now]);
      if (req.user.isManager) {
        db.execute('INSERT INTO user_properties (user_id, property_id) VALUES (?, ?)', [req.user.userId, id]);
      }
      audit.log(req.user, 'Created Property', 'Property', code, f['name'] as String);
    });
    return Reply.created(detail(db.one('SELECT * FROM properties WHERE id = ?', [id])!));
  }

  Future<Object?> _update(Req req) async {
    final f = await _readProperty(req);
    final p = _load(req, req.param('id'));
    db.transaction(() {
      db.execute(
          'UPDATE properties SET name = ?, type = ?, address = ?, city = ?, owner_name = ?, contact_number = ?, '
          'floors = ?, description = ?, updated_at = ? WHERE id = ?',
          [f['name'], f['type'], f['address'], f['city'], f['owner_name'], f['contact_number'], f['floors'],
            f['description'], instant(), p['id']]);
      audit.log(req.user, 'Updated Property', 'Property', p['code'] as String, f['name'] as String);
    });
    return detail(db.one('SELECT * FROM properties WHERE id = ?', [p['id']])!);
  }

  Future<Object?> _setStatus(Req req) async {
    final body = await req.json();
    (Check(body)..notNull('status')).done();
    final status = body['status'];
    if (status != 'ACTIVE' && status != 'INACTIVE') throw ApiError.badRequest('Malformed request');
    final p = _load(req, req.param('id'));
    db.transaction(() {
      if (status == 'INACTIVE' &&
          db.one("SELECT 1 FROM units WHERE property_id = ? AND status = 'OCCUPIED'", [p['id']]) != null) {
        throw ApiError.badRequest('Cannot deactivate a property that has occupied units');
      }
      db.execute('UPDATE properties SET status = ?, updated_at = ? WHERE id = ?', [status, instant(), p['id']]);
      audit.log(req.user, status == 'ACTIVE' ? 'Activated Property' : 'Deactivated Property', 'Property',
          p['code'] as String, p['name'] as String);
    });
    return detail(db.one('SELECT * FROM properties WHERE id = ?', [p['id']])!);
  }

  // ---------------------------------------------------------------- Units

  Future<Object?> _listUnits(Req req) async {
    final scope = Scope(db, req.user);
    final rows = db.query('SELECT u.*, p.name AS p_name FROM units u JOIN properties p ON p.id = u.property_id')
        .where((u) => scope.allows(u['property_id'] as String))
        .toList()
      ..sort((a, b) {
        final byProperty = (a['p_name'] as String).compareTo(b['p_name'] as String);
        if (byProperty != 0) return byProperty;
        final byFloor = (a['floor'] as String).compareTo(b['floor'] as String);
        return byFloor != 0 ? byFloor : (a['unit_no'] as String).compareTo(b['unit_no'] as String);
      });
    return [for (final u in rows) views.unit(u)];
  }

  Future<Map<String, Object?>> _readUnit(Req req) async {
    final body = await req.json();
    final c = Check(body)
      ..notBlank('floor')
      ..size('floor', max: 20)
      ..notBlank('unitNo')
      ..size('unitNo', max: 30);
    final rent = c.money('monthlyRent', positive: true, required: true);
    final service = c.money('serviceCharge');
    final utility = c.money('utilityCharge');
    final other = c.money('otherCharge');
    final deposit = c.money('securityDeposit');
    c.done();
    return {
      'floor': c.text('floor')!.trim(),
      'unit_no': c.text('unitNo')!.trim(),
      'unit_type': c.text('unitType'),
      'size': c.text('size'),
      'monthly_rent': rent,
      'service_charge': service ?? 0,
      'utility_charge': utility ?? 0,
      'other_charge': other ?? 0,
      'security_deposit': deposit ?? 0,
      'status': enumField(UnitStatus.values, body['status'])?.name.toUpperCase(),
    };
  }

  void _checkUnitNo(String propertyId, String unitNo, String? exceptId) {
    if (db.one('SELECT 1 FROM units WHERE property_id = ? AND unit_no = ? AND id IS NOT ?',
            [propertyId, unitNo, exceptId]) !=
        null) {
      throw ApiError.conflict('Unit $unitNo already exists in this property');
    }
  }

  static const _occupiedByAgreement = 'A unit becomes Occupied automatically when an agreement is activated';

  Future<Object?> _createUnit(Req req) async {
    final f = await _readUnit(req);
    final p = _load(req, req.param('id'));
    final id = newId();
    db.transaction(() {
      final code = nextCode(db, req.user.orgId, 'U', start: 1001);
      final status = f['status'] ?? 'AVAILABLE';
      if (status == 'OCCUPIED') throw ApiError.badRequest(_occupiedByAgreement);
      _checkUnitNo(p['id'] as String, f['unit_no'] as String, null);
      final now = instant();
      db.execute(
          'INSERT INTO units (id, org_id, property_id, code, floor, unit_no, unit_type, size, monthly_rent, '
          'service_charge, utility_charge, other_charge, security_deposit, status, created_at, updated_at) '
          'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
          [id, req.user.orgId, p['id'], code, f['floor'], f['unit_no'], f['unit_type'], f['size'],
            f['monthly_rent'], f['service_charge'], f['utility_charge'], f['other_charge'], f['security_deposit'],
            status, now, now]);
      audit.log(req.user, 'Created Unit', 'Unit', code, '${p['name']} ${f['unit_no']}');
    });
    return Reply.created(views.unit(db.one('SELECT * FROM units WHERE id = ?', [id])!));
  }

  Future<Object?> _updateUnit(Req req) async {
    final f = await _readUnit(req);
    final u = _loadUnit(req, req.param('id'));
    db.transaction(() {
      final current = u['status'];
      final next = f['status'] ?? current;
      if (current == 'OCCUPIED' && next != 'OCCUPIED') {
        throw ApiError.badRequest('Unit is occupied. Terminate the agreement to change its status.');
      }
      if (current != 'OCCUPIED' && next == 'OCCUPIED') throw ApiError.badRequest(_occupiedByAgreement);
      _checkUnitNo(u['property_id'] as String, f['unit_no'] as String, u['id'] as String);
      db.execute(
          'UPDATE units SET floor = ?, unit_no = ?, unit_type = ?, size = ?, monthly_rent = ?, service_charge = ?, '
          'utility_charge = ?, other_charge = ?, security_deposit = ?, status = ?, updated_at = ? WHERE id = ?',
          [f['floor'], f['unit_no'], f['unit_type'], f['size'], f['monthly_rent'], f['service_charge'],
            f['utility_charge'], f['other_charge'], f['security_deposit'], next, instant(), u['id']]);
      audit.log(req.user, 'Updated Unit', 'Unit', u['code'] as String, f['unit_no'] as String);
    });
    return views.unit(db.one('SELECT * FROM units WHERE id = ?', [u['id']])!);
  }

  Future<Object?> _deleteUnit(Req req) async {
    final u = _loadUnit(req, req.param('id'));
    db.transaction(() {
      if (db.one('SELECT 1 FROM agreements WHERE unit_id = ?', [u['id']]) != null) {
        throw ApiError.conflict('Unit has agreement history; set it Inactive instead');
      }
      db.execute('DELETE FROM units WHERE id = ?', [u['id']]);
      audit.log(req.user, 'Deleted Unit', 'Unit', u['code'] as String, u['unit_no'] as String);
    });
    return Reply.noContent;
  }
}
