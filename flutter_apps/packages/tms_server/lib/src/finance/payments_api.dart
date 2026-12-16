import '../common/activity.dart';
import '../common/dates.dart';
import '../common/files.dart';
import '../common/money.dart';
import '../common/scope.dart';
import '../db/database.dart';
import '../http/api_error.dart';
import '../http/router.dart';
import '../http/validate.dart';
import '../rentals/views.dart';
import '../util.dart';
import 'receipt_pdf.dart';
import 'rent_api.dart';

/// Rent payments and money receipts (`/api/payments`).
class PaymentsApi {
  PaymentsApi(this.db, this.audit, this.notifications, this.views, this.rent);

  final Db db;
  final Audit audit;
  final Notifications notifications;
  final Views views;
  final RentApi rent;

  static const methods = {'CASH', 'BANK_TRANSFER', 'BKASH', 'NAGAD', 'OTHER'};

  void register(Router r) {
    r.get('/api/payments', Access.staff, _list);
    r.get('/api/payments/{id}', Access.staff, (req) => views.payment(_load(req, req.param('id'))));
    r.post('/api/payments', Access.staff, _create);
    r.get('/api/payments/{id}/receipt', Access.staff, (req) => receipt(_load(req, req.param('id'))));
    r.get('/api/payments/{id}/receipt.pdf', Access.staff, (req) => receiptFile(_load(req, req.param('id'))));
    r.post('/api/payments/{id}/void', Access.admin, _void);
  }

  Row _load(Req req, String id) {
    final p = db.one('SELECT * FROM payments WHERE id = ?', [id]) ?? (throw ApiError.notFound('Payment'));
    Scope(db, req.user).check(p['property_id'] as String);
    return p;
  }

  Future<Object?> _list(Req req) async {
    final scope = Scope(db, req.user);
    final from = parseDay(req.query['from']);
    final to = parseDay(req.query['to']);
    final method = req.query['method'];
    if (method != null && !methods.contains(method)) throw ApiError.badRequest('Malformed request');
    final includeVoided = switch (req.query['includeVoided']) {
      null || 'false' => false,
      'true' => true,
      _ => throw ApiError.badRequest('Malformed request'),
    };
    final items = <Row>[
      for (final p in db.query('SELECT * FROM payments ORDER BY payment_date DESC, created_at DESC'))
        if (scope.allows(p['property_id'] as String) &&
            (includeVoided || p['voided'] == 0) &&
            (from == null || (p['payment_date'] as String).compareTo(iso(from)) >= 0) &&
            (to == null || (p['payment_date'] as String).compareTo(iso(to)) <= 0) &&
            (method == null || p['method'] == method) &&
            (req.query['propertyId'] == null || p['property_id'] == req.query['propertyId']) &&
            (req.query['tenantId'] == null || p['tenant_id'] == req.query['tenantId']))
          p,
    ];
    var total = 0;
    for (final p in items) {
      if (p['voided'] == 0) total += p['amount'] as int;
    }
    return {'total': Money.json(total), 'items': [for (final p in items) views.payment(p)]};
  }

  Future<Object?> _create(Req req) async {
    final body = await req.json();
    final c = Check(body)
      ..notNull('invoiceId')
      ..notNull('method');
    final amount = c.money('amount', positive: true, required: true);
    final date = c.date('paymentDate');
    c.done();
    final method = body['method'];
    if (!methods.contains(method)) throw ApiError.badRequest('Malformed request');
    final inv = rent.load(req, c.text('invoiceId')!);
    final id = newId();
    db.transaction(() {
      if (!Views.isOpen(inv['status'])) {
        throw ApiError.badRequest('Invoice is ${(inv['status'] as String).toLowerCase().replaceAll('_', ' ')}');
      }
      final currency = views.currency();
      if (amount! > Views.dueOf(inv)) {
        throw ApiError.badRequest(
            'Amount exceeds the outstanding balance (${Money.format(Views.dueOf(inv), currency)})');
      }
      final reference = c.text('referenceNo');
      if (method != 'CASH' && isBlank(reference)) {
        throw ApiError.badRequest('Transaction/reference number is required for $method');
      }
      final paidOn = date ?? today();
      if (paidOn.isAfter(today())) throw ApiError.badRequest('Payment date cannot be in the future');
      final code = nextCode(db, req.user.orgId, 'PAY', start: 1001);
      final receiptNo = nextCode(db, req.user.orgId, 'RCPT', start: 1, pad: 6);
      final now = instant();
      db.execute(
          'INSERT INTO payments (id, org_id, code, receipt_no, invoice_id, tenant_id, unit_id, property_id, payment_date, '
          'amount, method, reference_no, remarks, recorded_by, voided, created_at, updated_at) '
          'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 0, ?, ?)',
          [id, req.user.orgId, code, receiptNo, inv['id'], inv['tenant_id'], inv['unit_id'], inv['property_id'],
            iso(paidOn), amount, method, reference?.trim(), c.text('remarks'), req.user.name, now, now]);
      rent.recalculate(inv['id'] as String);
      audit.log(req.user, 'Payment Entry', 'Payment', code,
          '${Money.format(amount, currency)} for ${inv['code']} ($receiptNo)');
      final after = db.one('SELECT * FROM rent_invoices WHERE id = ?', [inv['id']])!;
      notifications.notifyTenant(inv['tenant_id'] as String, 'Payment received',
          'We received ${Money.format(amount, currency)} ($receiptNo). Outstanding for '
          '${showMonth(dayOf(inv['billing_month'] as String))}: ${Money.format(Views.dueOf(after), currency)}.');
    });
    return Reply.created(receipt(db.one('SELECT * FROM payments WHERE id = ?', [id])!));
  }

  Future<Object?> _void(Req req) async {
    final body = await req.json();
    (Check(body)..notBlank('reason')).done();
    final reason = body['reason'] as String;
    final p = _load(req, req.param('id'));
    db.transaction(() {
      if (p['voided'] == 1) throw ApiError.badRequest('Payment is already voided');
      db.execute('UPDATE payments SET voided = 1, void_reason = ?, voided_at = ?, updated_at = ? WHERE id = ?',
          [reason.trim(), instant(), instant(), p['id']]);
      rent.recalculate(p['invoice_id'] as String);
      audit.log(req.user, 'Payment Modification', 'Payment', p['code'] as String,
          'Voided ${Money.format(p['amount'] as int, views.currency())}: $reason');
    });
    return views.payment(db.one('SELECT * FROM payments WHERE id = ?', [p['id']])!);
  }

  // ---------------------------------------------------------------- Receipts

  /// The receipt object, with a plain-text version for sharing (`text`).
  Map<String, Object?> receipt(Row p) {
    final org = db.one('SELECT name, currency FROM organizations LIMIT 1')!;
    final inv = db.one('SELECT * FROM rent_invoices WHERE id = ?', [p['invoice_id']])!;
    final tenant = db.one('SELECT name, code FROM tenants WHERE id = ?', [p['tenant_id']]);
    final currency = org['currency'] as String;
    final month = showMonth(dayOf(inv['billing_month'] as String));
    final due = Views.dueOf(inv);
    final voided = p['voided'] == 1;
    final line = '-' * 36;
    final text = StringBuffer()
      ..writeln((org['name'] as String).toUpperCase())
      ..writeln('MONEY RECEIPT')
      ..writeln(line)
      ..writeln('Receipt No : ${p['receipt_no']}')
      ..writeln('Date       : ${p['payment_date']}')
      ..writeln('Tenant     : ${tenant?['name']} (${tenant?['code'] ?? ''})')
      ..writeln('Unit       : ${views.propertyName(p['property_id'])} • ${views.unitNo(p['unit_id'])}')
      ..writeln('Invoice    : ${inv['code']} ($month)')
      ..writeln(line)
      ..writeln('Amount Paid: ${Money.format(p['amount'] as int, currency)}')
      ..writeln('Method     : ${p['method']}');
    if (!isBlank(p['reference_no'])) text.writeln('Reference  : ${p['reference_no']}');
    text
      ..writeln('Balance    : ${Money.format(due, currency)}')
      ..writeln('Received by: ${p['recorded_by']}');
    if (voided) text.writeln('*** VOIDED: ${p['void_reason']} ***');
    return {
      'organization': org['name'],
      'receiptNo': p['receipt_no'],
      'date': p['payment_date'],
      'tenantName': tenant?['name'],
      'tenantCode': tenant?['code'] ?? '',
      'propertyName': views.propertyName(p['property_id']),
      'unitNo': views.unitNo(p['unit_id']),
      'invoiceCode': inv['code'],
      'billingMonth': month,
      'invoiceTotal': Money.json(Views.totalOf(inv)),
      'amountPaid': Money.json(p['amount'] as int),
      'method': p['method'],
      'referenceNo': p['reference_no'],
      'balanceAfter': Money.json(due),
      'remarks': p['remarks'],
      'receivedBy': p['recorded_by'],
      'voided': voided,
      'voidReason': p['void_reason'],
      'currency': currency,
      'text': text.toString(),
    };
  }

  Future<Object?> receiptFile(Row p) async {
    final bytes = await receiptPdf(receipt(p));
    final name = 'receipt-${(p['receipt_no'] as String).replaceAll(RegExp('[^A-Za-z0-9-]'), '')}.pdf';
    return FileStore.download(bytes, 'application/pdf', name);
  }
}
