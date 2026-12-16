import '../auth/auth_user.dart';
import '../common/activity.dart';
import '../common/files.dart';
import '../common/scope.dart';
import '../db/database.dart';
import '../http/api_error.dart';
import '../http/router.dart';
import '../http/validate.dart';
import '../rentals/views.dart';
import '../util.dart';

/// Maintenance requests: staff (`/api/maintenance`) and tenants (`/api/me/maintenance`).
class MaintenanceApi {
  MaintenanceApi(this.db, this.audit, this.notifications, this.views, this.files);

  final Db db;
  final Audit audit;
  final Notifications notifications;
  final Views views;
  final FileStore files;

  static const types = ['ELECTRICAL', 'PLUMBING', 'GAS', 'LIFT', 'AC', 'WATER', 'GENERAL'];
  static const priorities = ['LOW', 'MEDIUM', 'HIGH', 'URGENT'];
  static const statuses = ['OPEN', 'ASSIGNED', 'IN_PROGRESS', 'COMPLETED', 'CLOSED'];
  static const pending = "status NOT IN ('COMPLETED', 'CLOSED')";

  void register(Router r) {
    r.get('/api/maintenance', Access.staff, _list);
    r.get('/api/maintenance/{id}', Access.staff, (req) => view(_load(req), history: true));
    r.post('/api/maintenance', Access.staff, _create);
    r.post('/api/maintenance/{id}/assign', Access.staff, _assign);
    r.post('/api/maintenance/{id}/status', Access.staff, _setStatus);
    r.post('/api/maintenance/{id}/attachment', Access.staff, (req) => _attach(req, _load(req)));
    r.get('/api/maintenance/{id}/attachment', Access.staff, (req) => _download(req, _load(req)));

    r.get('/api/me/maintenance', Access.tenant, (req) => [
          for (final m in db.query(
              'SELECT * FROM maintenance_requests WHERE tenant_id = ? ORDER BY created_at DESC', [tenantOf(req.user)]))
            view(m),
        ]);
    r.get('/api/me/maintenance/{id}', Access.tenant, (req) => view(_own(req), history: true));
    r.post('/api/me/maintenance', Access.tenant, _create);
    r.post('/api/me/maintenance/{id}/attachment', Access.tenant, (req) => _attach(req, _own(req)));
    r.get('/api/me/maintenance/{id}/attachment', Access.tenant, (req) => _download(req, _own(req)));
  }

  /// The tenant record behind a tenant login.
  static String tenantOf(AuthUser user) =>
      user.tenantId ?? (throw ApiError.forbidden('Your login is not linked to a tenant record'));

  Row _load(Req req) {
    final m = db.one('SELECT * FROM maintenance_requests WHERE id = ?', [req.param('id')]) ??
        (throw ApiError.notFound('Request'));
    Scope(db, req.user).check(m['property_id'] as String);
    return m;
  }

  Row _own(Req req) {
    final tenantId = tenantOf(req.user);
    return db.one('SELECT * FROM maintenance_requests WHERE id = ? AND tenant_id = ?', [req.param('id'), tenantId]) ??
        (throw ApiError.notFound('Request'));
  }

  Map<String, Object?> view(Row m, {bool history = false}) => {
        'id': m['id'],
        'code': m['code'],
        'tenantId': m['tenant_id'],
        'tenantName': views.tenantName(m['tenant_id']),
        'unitId': m['unit_id'],
        'unitNo': views.unitNo(m['unit_id']),
        'propertyId': m['property_id'],
        'propertyName': views.propertyName(m['property_id']),
        'title': m['title'],
        'type': m['type'],
        'description': m['description'],
        'priority': m['priority'],
        'attachment': m['attachment'],
        'hasAttachment': m['attachment_key'] != null,
        'attachmentType': m['attachment_type'],
        'assignedTo': m['assigned_to'],
        'status': m['status'],
        'createdAt': m['created_at'],
        if (history)
          'history': [
            for (final h in db.query(
                'SELECT * FROM maintenance_history WHERE request_id = ? ORDER BY created_at', [m['id']]))
              {'status': h['status'], 'changedBy': h['changed_by'], 'note': h['note'], 'at': h['created_at']},
          ],
      };

  Row _get(Object? id) => db.one('SELECT * FROM maintenance_requests WHERE id = ?', [id])!;

  Future<Object?> _list(Req req) async {
    final scope = Scope(db, req.user);
    String? choice(String name, List<String> allowed) {
      final v = req.query[name];
      if (v != null && !allowed.contains(v)) throw ApiError.badRequest('Malformed request');
      return v;
    }

    final status = choice('status', statuses);
    final priority = choice('priority', priorities);
    final pendingOnly = switch (req.query['pendingOnly']) {
      null || 'false' => false,
      'true' => true,
      _ => throw ApiError.badRequest('Malformed request'),
    };
    final q = (req.query['q'] ?? '').trim().toLowerCase();
    final rows = <Row>[
      for (final m in db.query('SELECT * FROM maintenance_requests'))
        if (scope.allows(m['property_id'] as String) &&
            (!pendingOnly || (m['status'] != 'COMPLETED' && m['status'] != 'CLOSED')) &&
            (status == null || m['status'] == status) &&
            (priority == null || m['priority'] == priority) &&
            (req.query['propertyId'] == null || m['property_id'] == req.query['propertyId']))
          m,
    ];
    final out = [
      for (final m in rows)
        if (q.isEmpty ||
            [m['code'], m['title'], views.tenantName(m['tenant_id']), views.unitNo(m['unit_id'])]
                .any((v) => v != null && (v as String).toLowerCase().contains(q)))
          m,
    ]..sort((a, b) {
        final byPriority = priorities.indexOf(b['priority'] as String) - priorities.indexOf(a['priority'] as String);
        return byPriority != 0 ? byPriority : (b['created_at'] as String).compareTo(a['created_at'] as String);
      });
    return [for (final m in out) view(m)];
  }

  Future<Object?> _create(Req req) async {
    final body = await req.json();
    final c = Check(body)
      ..notBlank('title')
      ..size('title', max: 200)
      ..notNull('type')
      ..notNull('priority')
      ..notBlank('description');
    c.done();
    if (!types.contains(body['type']) || !priorities.contains(body['priority'])) {
      throw ApiError.badRequest('Malformed request');
    }
    final user = req.user;
    final String tenantId;
    if (user.isTenant) {
      tenantId = tenantOf(user);
    } else {
      tenantId = c.text('tenantId') ?? (throw ApiError.badRequest('Select the tenant'));
    }
    final id = newId();
    db.transaction(() {
      final a = db.one('SELECT * FROM agreements WHERE tenant_id = ? AND $currentAgreement LIMIT 1', [tenantId]) ??
          (throw ApiError.badRequest('Maintenance requests need an active rental agreement'));
      if (!user.isTenant) Scope(db, user).check(a['property_id'] as String);
      final code = nextCode(db, user.orgId, 'MR', start: 1001);
      final title = c.text('title')!.trim();
      final now = instant();
      db.execute(
          'INSERT INTO maintenance_requests (id, org_id, code, tenant_id, unit_id, property_id, title, type, description, '
          "priority, attachment, status, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 'OPEN', ?, ?)",
          [id, user.orgId, code, tenantId, a['unit_id'], a['property_id'], title, body['type'],
            c.text('description')!.trim(), body['priority'], c.text('attachment'), now, now]);
      _history(user, id, 'OPEN', null);
      audit.log(user, 'Created Maintenance Request', 'Maintenance', code, title);
      notifications.notifyStaff(a['property_id'] as String, 'New maintenance request',
          '$code: $title (${(body['priority'] as String).toLowerCase()})');
    });
    return Reply.created(view(_get(id), history: true));
  }

  void _history(AuthUser user, String requestId, String status, String? note) {
    final now = instant();
    db.execute(
        'INSERT INTO maintenance_history (id, org_id, request_id, status, changed_by, note, created_at, updated_at) '
        'VALUES (?, ?, ?, ?, ?, ?, ?, ?)',
        [newId(), user.orgId, requestId, status, user.name, note, now, now]);
  }

  void _changeStatus(AuthUser user, Row m, String status, String? note) {
    db.execute('UPDATE maintenance_requests SET status = ?, updated_at = ? WHERE id = ?', [status, instant(), m['id']]);
    _history(user, m['id'] as String, status, blankToNull(note));
    notifications.notifyTenant(m['tenant_id'] as String, 'Maintenance update',
        '${m['code']} "${m['title']}" is now ${status.toLowerCase().replaceAll('_', ' ')}.');
  }

  Future<Object?> _assign(Req req) async {
    final body = await req.json();
    final c = Check(body)
      ..notBlank('assignedTo')
      ..size('assignedTo', max: 150);
    c.done();
    final name = c.text('assignedTo')!.trim();
    final m = _load(req);
    db.transaction(() {
      if (m['status'] == 'CLOSED') throw ApiError.badRequest('Request is closed');
      db.execute('UPDATE maintenance_requests SET assigned_to = ?, updated_at = ? WHERE id = ?', [name, instant(), m['id']]);
      if (m['status'] == 'OPEN') _changeStatus(req.user, m, 'ASSIGNED', 'Assigned to $name');
      audit.log(req.user, 'Updated Maintenance Request', 'Maintenance', m['code'] as String, 'Assigned: $name');
    });
    return view(_get(m['id']), history: true);
  }

  Future<Object?> _setStatus(Req req) async {
    final body = await req.json();
    (Check(body)..notNull('status')).done();
    final status = body['status'];
    if (status is! String || !statuses.contains(status)) throw ApiError.badRequest('Malformed request');
    final note = Check(body).text('note');
    final m = _load(req);
    db.transaction(() {
      if (statuses.indexOf(status) <= statuses.indexOf(m['status'] as String)) {
        throw ApiError.badRequest('Status can only move forward');
      }
      if (isBlank(m['assigned_to'])) throw ApiError.badRequest('Assign the request to someone first');
      _changeStatus(req.user, m, status, note?.trim());
      audit.log(req.user, 'Updated Maintenance Request', 'Maintenance', m['code'] as String, 'Status: $status');
    });
    return view(_get(m['id']), history: true);
  }

  /// One photo or PDF per request; a new upload replaces the old one.
  Future<Object?> _attach(Req req, Row m) async {
    final upload = await FileStore.read(req);
    if (m['status'] == 'CLOSED') throw ApiError.badRequest('Request is closed');
    final type = FileStore.check(upload);
    final key = files.save(req.user.orgId, upload.bytes);
    try {
      db.transaction(() {
        db.execute(
            'UPDATE maintenance_requests SET attachment_key = ?, attachment_type = ?, attachment_size = ?, '
            'attachment_name = ?, updated_at = ? WHERE id = ?',
            [key, type, upload.bytes.length, FileStore.cleanName(upload.fileName), instant(), m['id']]);
        audit.log(req.user, 'Updated Maintenance Request', 'Maintenance', m['code'] as String, 'Attachment uploaded');
      });
    } catch (_) {
      files.delete(key);
      rethrow;
    }
    files.delete(m['attachment_key'] as String?);
    return view(_get(m['id']), history: true);
  }

  Object? _download(Req req, Row m) {
    if (m['attachment_key'] == null) throw ApiError.notFound('Attachment');
    final file = files.open(m['org_id'] as String, m['attachment_key'] as String) ?? (throw ApiError.notFound('File'));
    final type = m['attachment_type'] as String? ?? 'application/octet-stream';
    return FileStore.download(file.readAsBytesSync(), type,
        FileStore.downloadName(m['attachment_name'] as String?, m['code'] as String, type));
  }
}
