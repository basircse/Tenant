import '../auth/auth_user.dart';
import '../common/activity.dart';
import '../common/dates.dart';
import '../common/money.dart';
import '../common/scope.dart';
import '../db/database.dart';
import '../http/api_error.dart';
import '../http/router.dart';
import '../http/validate.dart';
import '../rentals/views.dart';
import '../util.dart';

/// Monthly rent invoices and dues (`/api/rents`, `/api/dues`).
class RentApi {
  RentApi(this.db, this.audit, this.notifications, this.views);

  final Db db;
  final Audit audit;
  final Notifications notifications;
  final Views views;

  static const _statuses = {'PENDING', 'PARTIALLY_PAID', 'PAID', 'OVERDUE', 'CANCELLED'};

  void register(Router r) {
    r.get('/api/rents', Access.staff, _list);
    r.get('/api/rents/{id}', Access.staff, (req) => views.invoiceDetail(load(req, req.param('id'))));
    r.post('/api/rents/generate', Access.staff, _generate);
    r.post('/api/rents/{id}/cancel', Access.staff, _cancel);
    r.get('/api/dues', Access.staff, _dues);
  }

  Row load(Req req, String id) {
    final i = db.one('SELECT * FROM rent_invoices WHERE id = ?', [id]) ?? (throw ApiError.notFound('Invoice'));
    Scope(db, req.user).check(i['property_id'] as String);
    return i;
  }

  String? _status(Req req) {
    final s = req.query['status'];
    if (s != null && !_statuses.contains(s)) throw ApiError.badRequest('Malformed request');
    return s;
  }

  Future<Object?> _list(Req req) async {
    final scope = Scope(db, req.user);
    final month = parseMonth(req.query['month']);
    final status = _status(req);
    final propertyId = req.query['propertyId'];
    final tenantId = req.query['tenantId'];
    final q = (req.query['q'] ?? '').trim().toLowerCase();
    final rows = <Row>[];
    for (final i in month == null
        ? db.query('SELECT * FROM rent_invoices')
        : db.query('SELECT * FROM rent_invoices WHERE billing_month = ?', [iso(month)])) {
      if (!scope.allows(i['property_id'] as String)) continue;
      if (propertyId != null && i['property_id'] != propertyId) continue;
      if (status != null && i['status'] != status) continue;
      if (tenantId != null && i['tenant_id'] != tenantId) continue;
      if (q.isNotEmpty &&
          ![i['code'], views.tenantName(i['tenant_id']), views.unitNo(i['unit_id']), views.propertyName(i['property_id'])]
              .any((v) => v != null && (v as String).toLowerCase().contains(q))) {
        continue;
      }
      rows.add(i);
    }
    final names = {for (final i in rows) i['id']: views.tenantName(i['tenant_id']) ?? ''};
    rows.sort((a, b) {
      final byMonth = (b['billing_month'] as String).compareTo(a['billing_month'] as String);
      return byMonth != 0 ? byMonth : names[a['id']]!.compareTo(names[b['id']]!);
    });
    return views.invoiceList(rows);
  }

  Future<Object?> _dues(Req req) async {
    final scope = Scope(db, req.user);
    final month = parseMonth(req.query['month']);
    final status = _status(req);
    final rows = [
      for (final i in db.query('SELECT * FROM rent_invoices WHERE $openInvoice'))
        if (Views.dueOf(i) > 0 &&
            scope.allows(i['property_id'] as String) &&
            (req.query['propertyId'] == null || i['property_id'] == req.query['propertyId']) &&
            (req.query['unitId'] == null || i['unit_id'] == req.query['unitId']) &&
            (req.query['tenantId'] == null || i['tenant_id'] == req.query['tenantId']) &&
            (month == null || i['billing_month'] == iso(month)) &&
            (status == null || i['status'] == status))
          i,
    ]..sort((a, b) {
        final byLate = Views.daysOverdue(b).compareTo(Views.daysOverdue(a));
        return byLate != 0 ? byLate : Views.dueOf(b).compareTo(Views.dueOf(a));
      });
    return views.invoiceList(rows);
  }

  Future<Object?> _generate(Req req) async {
    final body = await req.json();
    (Check(body)..notNull('month')).done();
    final month = parseMonth(body['month'])!;
    final created = db.transaction(() => generate(month, req.user, Scope(db, req.user)));
    return {'month': isoMonth(month), 'created': created};
  }

  /// Creates the month's invoice for every current agreement that covers it and has none yet.
  /// [user] null = the daily job (no scope, audit as "System").
  int generate(Day month, AuthUser? user, Scope? scope) {
    final first = Day.utc(month.year, month.month);
    final last = lastDayOfMonth(first);
    final orgId = db.scalar('SELECT id FROM organizations LIMIT 1') as String;
    final currency = views.currency();
    var created = 0;
    for (final a in db.query('SELECT * FROM agreements WHERE $currentAgreement')) {
      if (scope != null && !scope.allows(a['property_id'] as String)) continue;
      final start = dayOf(a['start_date'] as String), end = dayOf(a['end_date'] as String);
      if (start.isAfter(last) || end.isBefore(first)) continue;
      if (db.one("SELECT 1 FROM rent_invoices WHERE agreement_id = ? AND billing_month = ? AND status <> 'CANCELLED'",
              [a['id'], iso(first)]) !=
          null) {
        continue;
      }
      final dueDay = (a['due_day'] as int).clamp(1, 28);
      final due = Day.utc(first.year, first.month, dueDay);
      final code = nextCode(db, orgId, 'INV', start: 1);
      final now = instant();
      db.execute(
          'INSERT INTO rent_invoices (id, org_id, code, tenant_id, agreement_id, unit_id, property_id, billing_month, '
          'due_date, rent_amount, service_charge, utility_charge, other_charge, paid_amount, status, created_at, updated_at) '
          "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 0, 'PENDING', ?, ?)",
          [newId(), orgId, code, a['tenant_id'], a['id'], a['unit_id'], a['property_id'], iso(first), iso(due),
            a['monthly_rent'], a['service_charge'], a['utility_charge'], a['other_charge'], now, now]);
      notifications.notifyTenant(a['tenant_id'] as String, 'Rent generated',
          'Rent for ${showMonth(first)}: ${Money.format(Views.chargesTotal(a), currency)}, due ${showDay(due)}.');
      created++;
    }
    if (created > 0) {
      audit.log(user, 'Generated Rent', 'Rent', isoMonth(first), '$created invoice(s)${user == null ? ' (automatic)' : ''}');
    }
    refreshStatuses();
    return created;
  }

  Future<Object?> _cancel(Req req) async {
    final body = await req.json();
    (Check(body)..notBlank('reason')).done();
    final reason = body['reason'] as String;
    final i = load(req, req.param('id'));
    db.transaction(() {
      if (!Views.isOpen(i['status'])) throw ApiError.badRequest('Invoice is ${(i['status'] as String).toLowerCase()}');
      if ((i['paid_amount'] as int) > 0) throw ApiError.conflict('Invoice has payments. Void the payments first.');
      db.execute("UPDATE rent_invoices SET status = 'CANCELLED', cancel_reason = ?, updated_at = ? WHERE id = ?",
          [reason.trim(), instant(), i['id']]);
      audit.log(req.user, 'Cancelled Invoice', 'Rent', i['code'] as String, reason);
    });
    return views.invoiceDetail(db.one('SELECT * FROM rent_invoices WHERE id = ?', [i['id']])!);
  }

  // ---------------------------------------------------------------- Status rules

  static String statusFor(Row inv, int paid) {
    if (paid >= Views.totalOf(inv)) return 'PAID';
    if (dayOf(inv['due_date'] as String).isBefore(today())) return 'OVERDUE';
    if (paid > 0) return 'PARTIALLY_PAID';
    return 'PENDING';
  }

  /// After a payment or a void: paid amount = the invoice's non-voided payments.
  void recalculate(String invoiceId) {
    final inv = db.one('SELECT * FROM rent_invoices WHERE id = ?', [invoiceId])!;
    if (inv['status'] == 'CANCELLED') return;
    final paid = db.scalar('SELECT COALESCE(SUM(amount), 0) FROM payments WHERE invoice_id = ? AND voided = 0',
        [invoiceId]) as int;
    db.execute('UPDATE rent_invoices SET paid_amount = ?, status = ?, updated_at = ? WHERE id = ?',
        [paid, statusFor(inv, paid), instant(), invoiceId]);
  }

  /// Updates open invoices' statuses and sends "due soon" / "overdue" alerts (once each).
  void refreshStatuses() {
    final now = today();
    final currency = views.currency();
    for (final inv in db.query('SELECT * FROM rent_invoices WHERE $openInvoice')) {
      final status = statusFor(inv, inv['paid_amount'] as int);
      final id = inv['id'] as String;
      if (status != inv['status']) {
        db.execute('UPDATE rent_invoices SET status = ?, updated_at = ? WHERE id = ?', [status, instant(), id]);
      }
      if (!Views.isOpen(status)) continue;
      final dueDate = dayOf(inv['due_date'] as String);
      final overdue = status == 'OVERDUE';
      final dueSoon = !dueDate.isBefore(now) && !dueDate.isAfter(addDays(now, 3));
      if (!overdue && !dueSoon) continue;
      final month = showMonth(dayOf(inv['billing_month'] as String));
      final due = Money.format(Views.dueOf(inv), currency);
      final who = '${views.tenantName(inv['tenant_id'])}, unit ${views.unitNo(inv['unit_id'])}';
      final tenantId = inv['tenant_id'] as String;
      final propertyId = inv['property_id'] as String;
      if (overdue) {
        notifications.notifyTenant(
            tenantId, 'Payment overdue', 'Rent for $month ($due) was due on ${showDay(dueDate)}.', 'overdue:$id');
        notifications.notifyStaff(propertyId, 'Overdue rent',
            'Invoice ${inv['code']} ($who): $due for $month is overdue.', 'overdue:$id');
      } else {
        notifications.notifyTenant(
            tenantId, 'Rent due', 'Rent for $month ($due) is due on ${showDay(dueDate)}.', 'due:$id');
        notifications.notifyStaff(propertyId, 'Rent due soon',
            'Invoice ${inv['code']} ($who): $due for $month is due on ${showDay(dueDate)}.', 'due:$id');
      }
    }
  }
}
