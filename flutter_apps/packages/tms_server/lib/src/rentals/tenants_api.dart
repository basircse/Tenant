import '../common/activity.dart';
import '../common/files.dart';
import '../common/scope.dart';
import '../db/database.dart';
import '../http/api_error.dart';
import '../http/router.dart';
import '../http/validate.dart';
import '../users/users_api.dart';
import '../util.dart';
import 'views.dart';

/// Tenant records, their portal logins and documents (`/api/tenants`), for administrators and managers.
class TenantsApi {
  TenantsApi(this.db, this.audit, this.notifications, this.views, this.users, this.files);

  final Db db;
  final Audit audit;
  final Notifications notifications;
  final Views views;
  final UsersApi users;
  final FileStore files;

  static const _mobile = r'\+?\d{10,14}';

  void register(Router r) {
    r.get('/api/tenants', Access.staff, _list);
    r.get('/api/tenants/{id}', Access.staff, (req) => detail(_load(req, req.param('id'))));
    r.post('/api/tenants', Access.staff, _create);
    r.put('/api/tenants/{id}', Access.staff, _update);
    r.post('/api/tenants/{id}/documents', Access.staff, _addReference);
    r.post('/api/tenants/{id}/documents/upload', Access.staff, _upload);
    r.get('/api/tenants/{id}/documents/{documentId}/file', Access.staff, _download);
    r.delete('/api/tenants/{id}/documents/{documentId}', Access.staff, _removeDocument);
  }

  /// A manager may see a tenant who has no agreements yet, or any agreement in their properties.
  bool _visible(Scope scope, String tenantId) {
    if (scope.properties == null) return true;
    final props = [for (final a in db.query('SELECT property_id FROM agreements WHERE tenant_id = ?', [tenantId])) a['property_id']];
    return props.isEmpty || props.any((p) => scope.allows(p as String));
  }

  Row _load(Req req, String id) {
    final t = db.one('SELECT * FROM tenants WHERE id = ?', [id]) ?? (throw ApiError.notFound('Tenant'));
    if (!_visible(Scope(db, req.user), id)) {
      throw ApiError.forbidden("You are not assigned to this tenant's property");
    }
    return t;
  }

  Map<String, Object?> detail(Row t) {
    final login = db.one('SELECT username, status FROM users WHERE tenant_id = ?', [t['id']]);
    return {
      'tenant': views.tenant(t),
      'portalUsername': login?['username'],
      'portalStatus': login?['status'],
      'documents': [
        for (final d in db.query('SELECT * FROM tenant_documents WHERE tenant_id = ? ORDER BY created_at', [t['id']]))
          views.document(d),
      ],
    };
  }

  Future<Object?> _list(Req req) async {
    final scope = Scope(db, req.user);
    final status = req.query['status'];
    if (status != null && !const {'ACTIVE', 'INACTIVE', 'PREVIOUS'}.contains(status)) {
      throw ApiError.badRequest('Malformed request');
    }
    final propertyId = req.query['propertyId'];
    final q = (req.query['q'] ?? '').trim().toLowerCase();
    final out = <Map<String, Object?>>[];
    for (final t in db.query('SELECT * FROM tenants ORDER BY name COLLATE NOCASE')) {
      if (!_visible(scope, t['id'] as String)) continue;
      if (status != null && t['status'] != status) continue;
      final view = views.tenant(t);
      final current = view['currentUnit'] as Map<String, Object?>?;
      if (propertyId != null && current?['propertyId'] != propertyId) continue;
      if (q.isNotEmpty &&
          ![t['name'], t['code'], t['mobile'], t['email'], t['nid'], current?['unitNo']]
              .any((v) => v != null && (v as String).toLowerCase().contains(q))) {
        continue;
      }
      out.add(view);
    }
    return out;
  }

  Future<_TenantRequest> _read(Req req) async {
    final body = await req.json();
    final c = Check(body)
      ..notBlank('name')
      ..size('name', max: 150)
      ..notBlank('mobile')
      ..pattern('mobile', _mobile, 'invalid mobile number')
      ..email('email')
      ..notBlank('nid')
      ..size('nid', max: 50);
    c.date('dateOfBirth', past: true);
    final login = body['login'];
    if (login != null && login is! Map) throw ApiError.badRequest('Malformed request');
    String? username, password;
    if (login is Map) {
      final l = Check(Map<String, Object?>.from(login))
        ..notBlank('username')
        ..size('username', min: 3, max: 60)
        ..notBlank('password');
      c.absorb('login', l);
      username = l.text('username')?.trim();
      password = l.text('password');
    }
    c.done();
    final status = body['status'];
    if (status != null && !const {'ACTIVE', 'INACTIVE', 'PREVIOUS'}.contains(status)) {
      throw ApiError.badRequest('Malformed request');
    }
    return _TenantRequest(
      name: c.text('name')!.trim(),
      mobile: c.text('mobile')!.trim(),
      email: blankToNull(c.text('email')),
      nid: c.text('nid')!.trim(),
      dateOfBirth: body['dateOfBirth'] as String?,
      presentAddress: c.text('presentAddress'),
      emergencyContact: c.text('emergencyContact'),
      occupation: c.text('occupation'),
      status: status as String?,
      loginUsername: username,
      loginPassword: password,
    );
  }

  void _checkUnique(_TenantRequest r, String? exceptId) {
    if (db.one('SELECT 1 FROM tenants WHERE mobile = ? AND id IS NOT ?', [r.mobile, exceptId]) != null) {
      throw ApiError.conflict('Another tenant already uses this mobile number');
    }
    if (db.one('SELECT 1 FROM tenants WHERE nid = ? COLLATE NOCASE AND id IS NOT ?', [r.nid, exceptId]) != null) {
      throw ApiError.conflict('Another tenant already uses this NID/Passport number');
    }
  }

  Future<Object?> _create(Req req) async {
    final r = await _read(req);
    final id = newId();
    db.transaction(() {
      _checkUnique(r, null);
      final code = nextCode(db, req.user.orgId, 'T', start: 10001);
      final status = r.status == null || r.status == 'ACTIVE' ? 'INACTIVE' : r.status;
      final now = instant();
      db.execute(
          'INSERT INTO tenants (id, org_id, code, name, mobile, email, nid, date_of_birth, present_address, '
          'emergency_contact, occupation, status, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
          [id, req.user.orgId, code, r.name, r.mobile, r.email, r.nid, r.dateOfBirth, r.presentAddress,
            r.emergencyContact, r.occupation, status, now, now]);
      if (r.loginUsername != null) {
        users.createTenantLogin(req.user, id, r.name, r.email, r.mobile, r.loginUsername!, r.loginPassword!);
      }
      audit.log(req.user, 'Created Tenant', 'Tenant', code, r.name);
      notifications.notifyStaff(null, 'New tenant registered', '${r.name} ($code) was registered.');
    });
    return Reply.created(detail(db.one('SELECT * FROM tenants WHERE id = ?', [id])!));
  }

  Future<Object?> _update(Req req) async {
    final r = await _read(req);
    final t = _load(req, req.param('id'));
    final id = t['id'] as String;
    db.transaction(() {
      _checkUnique(r, id);
      var status = t['status'];
      final hasCurrent = db.one('SELECT 1 FROM agreements WHERE tenant_id = ? AND $currentAgreement', [id]) != null;
      if (!hasCurrent && r.status != null) {
        if (r.status == 'ACTIVE') {
          throw ApiError.badRequest('A tenant becomes Active automatically when an agreement is activated');
        }
        status = r.status;
      }
      db.execute(
          'UPDATE tenants SET name = ?, mobile = ?, email = ?, nid = ?, date_of_birth = ?, present_address = ?, '
          'emergency_contact = ?, occupation = ?, status = ?, updated_at = ? WHERE id = ?',
          [r.name, r.mobile, r.email, r.nid, r.dateOfBirth, r.presentAddress, r.emergencyContact, r.occupation,
            status, instant(), id]);
      if (r.loginUsername != null) {
        if (db.one('SELECT 1 FROM users WHERE tenant_id = ?', [id]) != null) {
          throw ApiError.conflict('This tenant already has a portal login');
        }
        users.createTenantLogin(req.user, id, r.name, r.email, r.mobile, r.loginUsername!, r.loginPassword!);
      }
      audit.log(req.user, 'Updated Tenant', 'Tenant', t['code'] as String, r.name);
    });
    return detail(db.one('SELECT * FROM tenants WHERE id = ?', [id])!);
  }

  // ---------------------------------------------------------------- Documents

  Future<Object?> _addReference(Req req) async {
    final body = await req.json();
    final c = Check(body)
      ..notBlank('name')
      ..size('name', max: 150)
      ..notBlank('docType')
      ..size('docType', max: 30)
      ..notBlank('reference');
    c.done();
    final t = _load(req, req.param('id'));
    final id = newId();
    db.transaction(() {
      final now = instant();
      db.execute(
          'INSERT INTO tenant_documents (id, org_id, tenant_id, name, doc_type, reference, created_at, updated_at) '
          'VALUES (?, ?, ?, ?, ?, ?, ?, ?)',
          [id, req.user.orgId, t['id'], c.text('name')!.trim(), c.text('docType')!.trim(),
            c.text('reference')!.trim(), now, now]);
      audit.log(req.user, 'Uploaded Tenant Document', 'Tenant', t['code'] as String, c.text('name')!.trim());
    });
    return Reply.created(views.document(db.one('SELECT * FROM tenant_documents WHERE id = ?', [id])!));
  }

  Future<Object?> _upload(Req req) async {
    final upload = await FileStore.read(req);
    final t = _load(req, req.param('id'));
    final name = (upload.fields['name'] ?? '').trim();
    final docType = (upload.fields['docType'] ?? '').trim();
    if (name.isEmpty || name.length > 150) {
      throw ApiError.badRequest('Document name is required (max 150 characters)');
    }
    if (docType.isEmpty || docType.length > 30) {
      throw ApiError.badRequest('Document type is required (max 30 characters)');
    }
    final type = FileStore.check(upload);
    final original = FileStore.cleanName(upload.fileName);
    final reference = blankToNull(upload.fields['reference']) ?? original ?? name;
    final key = files.save(req.user.orgId, upload.bytes);
    final id = newId();
    try {
      db.transaction(() {
        final now = instant();
        db.execute(
            'INSERT INTO tenant_documents (id, org_id, tenant_id, name, doc_type, reference, file_key, content_type, '
            'size_bytes, original_name, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
            [id, req.user.orgId, t['id'], name, docType, reference, key, type, upload.bytes.length, original, now,
              now]);
        audit.log(req.user, 'Uploaded Tenant Document', 'Tenant', t['code'] as String, '$name (file)');
      });
    } catch (_) {
      files.delete(key);
      rethrow;
    }
    return Reply.created(views.document(db.one('SELECT * FROM tenant_documents WHERE id = ?', [id])!));
  }

  Row _document(Req req) {
    final t = _load(req, req.param('id'));
    return db.one('SELECT * FROM tenant_documents WHERE id = ? AND tenant_id = ?', [req.param('documentId'), t['id']]) ??
        (throw ApiError.notFound('Document'));
  }

  Future<Object?> _download(Req req) async {
    final d = _document(req);
    final file = d['file_key'] == null ? null : files.open(req.user.orgId, d['file_key'] as String);
    if (file == null) throw ApiError.notFound('File');
    final type = d['content_type'] as String? ?? 'application/octet-stream';
    return FileStore.download(
        file.readAsBytesSync(), type, FileStore.downloadName(d['original_name'] as String?, d['name'] as String, type));
  }

  Future<Object?> _removeDocument(Req req) async {
    final d = _document(req);
    final code = db.scalar('SELECT code FROM tenants WHERE id = ?', [d['tenant_id']]) as String;
    db.transaction(() {
      db.execute('DELETE FROM tenant_documents WHERE id = ?', [d['id']]);
      audit.log(req.user, 'Removed Tenant Document', 'Tenant', code, d['name'] as String);
    });
    files.delete(d['file_key'] as String?);
    return Reply.noContent;
  }
}

class _TenantRequest {
  _TenantRequest({
    required this.name,
    required this.mobile,
    required this.email,
    required this.nid,
    required this.dateOfBirth,
    required this.presentAddress,
    required this.emergencyContact,
    required this.occupation,
    required this.status,
    required this.loginUsername,
    required this.loginPassword,
  });

  final String name, mobile, nid;
  final String? email, dateOfBirth, presentAddress, emergencyContact, occupation, status;
  final String? loginUsername, loginPassword;
}
