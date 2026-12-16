import '../common/dates.dart';
import '../common/files.dart';
import '../common/money.dart';
import '../common/scope.dart';
import '../db/database.dart';
import '../http/api_error.dart';
import '../http/router.dart';
import '../operations/expenses_api.dart';
import '../rentals/properties_api.dart';
import '../rentals/views.dart';
import '../util.dart';
import 'report_files.dart';
import 'report_table.dart';

/// Reports (`/api/reports`) as JSON, Excel or PDF, limited to the caller's properties.
class ReportsApi {
  ReportsApi(this.db, this.views, this.expenses);

  final Db db;
  final Views views;
  final ExpensesApi expenses;

  static const _types = [
    ('rent-roll', 'Rent Roll', false),
    ('collections', 'Collections', true),
    ('dues', 'Outstanding Dues', false),
    ('expenses', 'Expenses', true),
    ('profit-loss', 'Profit & Loss', true),
    ('occupancy', 'Occupancy', false),
    ('tenants', 'Tenants', false),
  ];

  void register(Router r) {
    r.get('/api/reports', Access.staff, (req) => [
          for (final t in _types) {'type': t.$1, 'title': t.$2, 'usesPeriod': t.$3},
        ]);
    r.get('/api/reports/{type}', Access.staff, _report);
  }

  Future<Object?> _report(Req req) async {
    final format = (req.query['format'] ?? 'json').toLowerCase();
    if (!const {'json', 'xlsx', 'pdf'}.contains(format)) throw ApiError.badRequest('format must be json, xlsx or pdf');
    final slug = req.param('type').toLowerCase();
    final type = _types.where((t) => t.$1 == slug).firstOrNull ??
        (throw ApiError(404, 'Unknown report "${req.param('type')}"', code: 'REPORT_TYPE'));
    final from = parseDay(req.query['from']);
    final to = parseDay(req.query['to']);
    final month = parseMonth(req.query['month']);
    final scope = Scope(db, req.user);
    final propertyId = req.query['propertyId'];
    String? propertyName;
    if (propertyId != null) {
      propertyName = db.scalar('SELECT name FROM properties WHERE id = ?', [propertyId]) as String? ??
          (throw ApiError.notFound('Property'));
      scope.check(propertyId);
    }
    final period = _Period.of(type.$3, from, to, month);
    final ctx = _Ctx(scope, propertyId, period, month);
    final subtitle = '${period.text}${propertyName == null ? '' : ' · $propertyName'}';
    final table = switch (slug) {
      'rent-roll' => _rentRoll(ctx, type.$2, subtitle),
      'collections' => _collections(ctx, type.$2, subtitle),
      'dues' => _dues(ctx, type.$2, subtitle),
      'expenses' => _expenses(ctx, type.$2, subtitle),
      'profit-loss' => _profitLoss(ctx, type.$2, subtitle),
      'occupancy' => _occupancy(ctx, type.$2, subtitle),
      _ => _tenants(ctx, type.$2, subtitle),
    };
    if (format == 'json') return table.toJson();
    final org = db.scalar('SELECT name FROM organizations LIMIT 1') as String;
    final name = '$slug-${period.label}.$format';
    if (format == 'xlsx') {
      return FileStore.download(xlsxReport(table, org, generatedStamp()),
          'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet', name);
    }
    return FileStore.download(await pdfReport(table, org, generatedStamp()), 'application/pdf', name);
  }

  // ---------------------------------------------------------------- Shared data

  bool _inProperty(_Ctx c, Object? propertyId) =>
      c.scope.allows(propertyId as String?) && (c.propertyId == null || propertyId == c.propertyId);

  static String label(Object? enumName) => (enumName as String)
      .toLowerCase()
      .split('_')
      .map((w) => w.isEmpty ? w : w[0].toUpperCase() + w.substring(1))
      .join(' ');

  static String monthShort(Day d) => showMonth(d).replaceFirstMapped(RegExp(r'^(\w{3})\w*'), (m) => m[1]!);

  static num m(int cents) => Money.json(cents);

  List<Row> _payments(_Ctx c) => [
        for (final p in db.query('SELECT * FROM payments WHERE voided = 0 ORDER BY payment_date, receipt_no'))
          if (_inProperty(c, p['property_id']) && c.period.contains(p['payment_date'] as String)) p,
      ];

  List<Row> _expenseRows(_Ctx c) {
    final rows = expenses.query(c.scope,
        propertyId: c.propertyId, from: c.period.from, to: c.period.to);
    // Oldest first; same-day rows keep their newest-first order (a stable sort).
    final indexed = rows.indexed.toList()
      ..sort((a, b) {
        final byDate = (a.$2['expense_date'] as String).compareTo(b.$2['expense_date'] as String);
        return byDate != 0 ? byDate : a.$1 - b.$1;
      });
    return [for (final e in indexed) e.$2];
  }

  // ---------------------------------------------------------------- Reports

  ReportTable _rentRoll(_Ctx c, String title, String subtitle) {
    final units = [
      for (final u in db.query("SELECT * FROM units WHERE status <> 'INACTIVE'"))
        if (_inProperty(c, u['property_id'])) u,
    ];
    final names = {for (final u in units) u['id']: views.propertyName(u['property_id']) ?? ''};
    units.sort((a, b) {
      for (final cmp in [
        names[a['id']]!.compareTo(names[b['id']]!),
        (a['floor'] as String).compareTo(b['floor'] as String),
        (a['unit_no'] as String).compareTo(b['unit_no'] as String),
      ]) {
        if (cmp != 0) return cmp;
      }
      return 0;
    });
    var rentTotal = 0, dueTotal = 0, occupied = 0;
    final rows = <Map<String, Object?>>[];
    for (final u in units) {
      final a = db.one('SELECT * FROM agreements WHERE unit_id = ? AND $currentAgreement LIMIT 1', [u['id']]);
      final rent = a == null ? Views.chargesTotal(u) : Views.chargesTotal(a);
      var due = 0;
      for (final i in db.query('SELECT * FROM rent_invoices WHERE unit_id = ? AND $openInvoice', [u['id']])) {
        due += Views.dueOf(i);
      }
      if (u['status'] == 'OCCUPIED') occupied++;
      rentTotal += rent;
      dueTotal += due;
      rows.add({
        'property': names[u['id']],
        'unit': u['unit_no'],
        'floor': u['floor'],
        'status': label(u['status']),
        'tenant': a == null ? null : views.tenantName(a['tenant_id']),
        'agreementEnd': a?['end_date'],
        'monthlyRent': m(rent),
        'outstanding': m(due),
      });
    }
    return ReportTable(
      title,
      subtitle,
      const [
        Col('property', 'Property', ColType.text),
        Col('unit', 'Unit', ColType.text),
        Col('floor', 'Floor', ColType.text),
        Col('status', 'Status', ColType.text),
        Col('tenant', 'Tenant', ColType.text),
        Col('agreementEnd', 'Agreement Ends', ColType.date),
        Col('monthlyRent', 'Monthly Rent', ColType.money),
        Col('outstanding', 'Outstanding', ColType.money),
      ],
      rows,
      {'property': 'Total (${rows.length} units)', 'monthlyRent': m(rentTotal), 'outstanding': m(dueTotal)},
      rows.isEmpty
          ? const []
          : [
              SummaryItem('Occupied units', occupied, ColType.number),
              SummaryItem('Other units', rows.length - occupied, ColType.number),
            ],
    );
  }

  ReportTable _collections(_Ctx c, String title, String subtitle) {
    final payments = _payments(c);
    final byMethod = <String, int>{};
    var total = 0;
    final rows = <Map<String, Object?>>[];
    for (final p in payments) {
      final inv = db.one('SELECT billing_month FROM rent_invoices WHERE id = ?', [p['invoice_id']]);
      final amount = p['amount'] as int;
      total += amount;
      byMethod[p['method'] as String] = (byMethod[p['method']] ?? 0) + amount;
      rows.add({
        'date': p['payment_date'],
        'receiptNo': p['receipt_no'],
        'tenant': views.tenantName(p['tenant_id']),
        'property': views.propertyName(p['property_id']),
        'unit': views.unitNo(p['unit_id']),
        'month': inv == null ? null : monthShort(dayOf(inv['billing_month'] as String)),
        'method': label(p['method']),
        'reference': p['reference_no'],
        'amount': m(amount),
      });
    }
    return ReportTable(
      title,
      subtitle,
      const [
        Col('date', 'Date', ColType.date),
        Col('receiptNo', 'Receipt No', ColType.text),
        Col('tenant', 'Tenant', ColType.text),
        Col('property', 'Property', ColType.text),
        Col('unit', 'Unit', ColType.text),
        Col('month', 'Rent Month', ColType.text),
        Col('method', 'Method', ColType.text),
        Col('reference', 'Reference', ColType.text),
        Col('amount', 'Amount', ColType.money),
      ],
      rows,
      {'date': 'Total (${rows.length} payments)', 'amount': m(total)},
      [
        for (final method in const ['CASH', 'BANK_TRANSFER', 'BKASH', 'NAGAD', 'OTHER'])
          if (byMethod.containsKey(method)) SummaryItem(label(method), m(byMethod[method]!), ColType.money),
      ],
    );
  }

  ReportTable _dues(_Ctx c, String title, String subtitle) {
    final invoices = [
      for (final i in db.query('SELECT * FROM rent_invoices WHERE $openInvoice'))
        if (Views.dueOf(i) > 0 &&
            _inProperty(c, i['property_id']) &&
            (c.month == null || i['billing_month'] == iso(c.month!)))
          i,
    ]..sort((a, b) {
        final byLate = Views.daysOverdue(b).compareTo(Views.daysOverdue(a));
        return byLate != 0 ? byLate : Views.dueOf(b).compareTo(Views.dueOf(a));
      });
    var billed = 0, paid = 0, due = 0, overdueCount = 0, overdueAmount = 0;
    final rows = <Map<String, Object?>>[];
    for (final i in invoices) {
      final d = Views.dueOf(i), late = Views.daysOverdue(i);
      billed += Views.totalOf(i);
      paid += i['paid_amount'] as int;
      due += d;
      if (late > 0) {
        overdueCount++;
        overdueAmount += d;
      }
      rows.add({
        'invoice': i['code'],
        'tenant': views.tenantName(i['tenant_id']),
        'property': views.propertyName(i['property_id']),
        'unit': views.unitNo(i['unit_id']),
        'month': monthShort(dayOf(i['billing_month'] as String)),
        'dueDate': i['due_date'],
        'total': m(Views.totalOf(i)),
        'paid': m(i['paid_amount'] as int),
        'due': m(d),
        'daysOverdue': late,
        'status': label(i['status']),
      });
    }
    return ReportTable(
      title,
      subtitle,
      const [
        Col('invoice', 'Invoice', ColType.text),
        Col('tenant', 'Tenant', ColType.text),
        Col('property', 'Property', ColType.text),
        Col('unit', 'Unit', ColType.text),
        Col('month', 'Rent Month', ColType.text),
        Col('dueDate', 'Due Date', ColType.date),
        Col('total', 'Billed', ColType.money),
        Col('paid', 'Paid', ColType.money),
        Col('due', 'Due', ColType.money),
        Col('daysOverdue', 'Days Overdue', ColType.number),
        Col('status', 'Status', ColType.text),
      ],
      rows,
      {'invoice': 'Total (${rows.length} invoices)', 'total': m(billed), 'paid': m(paid), 'due': m(due)},
      rows.isEmpty
          ? const []
          : [
              SummaryItem('Overdue invoices', overdueCount, ColType.number),
              SummaryItem('Overdue amount', m(overdueAmount), ColType.money),
            ],
    );
  }

  ReportTable _expenses(_Ctx c, String title, String subtitle) {
    final byCategory = <String, int>{};
    var total = 0;
    final rows = <Map<String, Object?>>[];
    for (final e in _expenseRows(c)) {
      final amount = e['amount'] as int;
      total += amount;
      byCategory[e['category'] as String] = (byCategory[e['category']] ?? 0) + amount;
      rows.add({
        'date': e['expense_date'],
        'category': e['category'],
        'property': e['property_id'] == null ? 'General' : views.propertyName(e['property_id']),
        'description': e['description'],
        'amount': m(amount),
      });
    }
    final categories = byCategory.keys.toList()..sort();
    return ReportTable(
      title,
      subtitle,
      const [
        Col('date', 'Date', ColType.date),
        Col('category', 'Category', ColType.text),
        Col('property', 'Property', ColType.text),
        Col('description', 'Description', ColType.text),
        Col('amount', 'Amount', ColType.money),
      ],
      rows,
      {'date': 'Total (${rows.length} expenses)', 'amount': m(total)},
      [for (final cat in categories) SummaryItem(cat, m(byCategory[cat]!), ColType.money)],
    );
  }

  static num? _margin(int income, int spent) => income <= 0 ? null : ((income - spent) * 1000 / income).round() / 10;

  ReportTable _profitLoss(_Ctx c, String title, String subtitle) {
    final collected = <String, int>{};
    for (final p in _payments(c)) {
      collected[p['property_id'] as String] = (collected[p['property_id']] ?? 0) + (p['amount'] as int);
    }
    final spent = <String, int>{};
    var general = 0;
    for (final e in _expenseRows(c)) {
      final pid = e['property_id'] as String?;
      if (pid == null) {
        general += e['amount'] as int;
      } else {
        spent[pid] = (spent[pid] ?? 0) + (e['amount'] as int);
      }
    }
    var totalIn = 0, totalOut = 0;
    final rows = <Map<String, Object?>>[];
    for (final p in db.query('SELECT id, name FROM properties ORDER BY name COLLATE NOCASE')) {
      if (!_inProperty(c, p['id'])) continue;
      final income = collected[p['id']] ?? 0, out = spent[p['id']] ?? 0;
      totalIn += income;
      totalOut += out;
      rows.add({'property': p['name'], 'collected': m(income), 'expenses': m(out), 'net': m(income - out),
        'margin': _margin(income, out)});
    }
    if (general > 0) {
      totalOut += general;
      rows.add({'property': 'General (all properties)', 'collected': m(0), 'expenses': m(general), 'net': m(-general)});
    }
    return ReportTable(
      title,
      subtitle,
      const [
        Col('property', 'Property', ColType.text),
        Col('collected', 'Rent Collected', ColType.money),
        Col('expenses', 'Expenses', ColType.money),
        Col('net', 'Net', ColType.money),
        Col('margin', 'Margin', ColType.percent),
      ],
      rows,
      {'property': 'Total', 'collected': m(totalIn), 'expenses': m(totalOut), 'net': m(totalIn - totalOut),
        'margin': _margin(totalIn, totalOut)},
    );
  }

  ReportTable _occupancy(_Ctx c, String title, String subtitle) {
    var n = 0, occ = 0, vac = 0, other = 0;
    final rows = <Map<String, Object?>>[];
    for (final p in db.query('SELECT id, name FROM properties ORDER BY name COLLATE NOCASE')) {
      if (!_inProperty(c, p['id'])) continue;
      final units = db.query("SELECT status FROM units WHERE property_id = ? AND status <> 'INACTIVE'", [p['id']]);
      final o = units.where((u) => u['status'] == 'OCCUPIED').length;
      final v = units.where((u) => u['status'] == 'AVAILABLE').length;
      n += units.length;
      occ += o;
      vac += v;
      other += units.length - o - v;
      rows.add({'property': p['name'], 'units': units.length, 'occupied': o, 'vacant': v, 'other': units.length - o - v,
        'occupancy': units.isEmpty ? 0.0 : PropertiesApi.percent(o, units.length)});
    }
    return ReportTable(
      title,
      subtitle,
      const [
        Col('property', 'Property', ColType.text),
        Col('units', 'Units', ColType.number),
        Col('occupied', 'Occupied', ColType.number),
        Col('vacant', 'Vacant', ColType.number),
        Col('other', 'Reserved / Maintenance', ColType.number),
        Col('occupancy', 'Occupancy', ColType.percent),
      ],
      rows,
      {'property': 'Total', 'units': n, 'occupied': occ, 'vacant': vac, 'other': other,
        'occupancy': n == 0 ? 0.0 : PropertiesApi.percent(occ, n)},
    );
  }

  ReportTable _tenants(_Ctx c, String title, String subtitle) {
    var rentTotal = 0, dueTotal = 0;
    final rows = <Map<String, Object?>>[];
    for (final t in db.query('SELECT * FROM tenants ORDER BY name COLLATE NOCASE')) {
      if (c.scope.properties != null) {
        final props = db.query('SELECT property_id FROM agreements WHERE tenant_id = ?', [t['id']]);
        if (props.isNotEmpty && !props.any((p) => c.scope.allows(p['property_id'] as String))) continue;
      }
      final a = db.one('SELECT * FROM agreements WHERE tenant_id = ? AND $currentAgreement LIMIT 1', [t['id']]);
      if (c.propertyId != null && a?['property_id'] != c.propertyId) continue;
      final due = views.outstanding(t['id'] as String);
      dueTotal += due;
      if (a != null) rentTotal += Views.chargesTotal(a);
      rows.add({
        'code': t['code'],
        'name': t['name'],
        'phone': t['mobile'],
        'property': a == null ? null : views.propertyName(a['property_id']),
        'unit': a == null ? null : views.unitNo(a['unit_id']),
        'status': label(t['status']),
        'monthlyRent': a == null ? null : m(Views.chargesTotal(a)),
        'outstanding': m(due),
      });
    }
    return ReportTable(
      title,
      subtitle,
      const [
        Col('code', 'Code', ColType.text),
        Col('name', 'Name', ColType.text),
        Col('phone', 'Phone', ColType.text),
        Col('property', 'Property', ColType.text),
        Col('unit', 'Unit', ColType.text),
        Col('status', 'Status', ColType.text),
        Col('monthlyRent', 'Monthly Rent', ColType.money),
        Col('outstanding', 'Outstanding', ColType.money),
      ],
      rows,
      {'code': 'Total (${rows.length} tenants)', 'monthlyRent': m(rentTotal), 'outstanding': m(dueTotal)},
    );
  }
}

class _Ctx {
  _Ctx(this.scope, this.propertyId, this.period, this.month);

  final Scope scope;
  final String? propertyId;
  final _Period period;
  final Day? month;
}

/// The dates a report covers, with its file-name label and subtitle text.
class _Period {
  _Period(this.from, this.to, this.label, this.text);

  final Day? from;
  final Day? to;
  final String label;
  final String text;

  bool contains(String isoDate) =>
      (from == null || isoDate.compareTo(iso(from!)) >= 0) && (to == null || isoDate.compareTo(iso(to!)) <= 0);

  static String _day(Day d) => '${d.day} ${ReportsApi.monthShort(d)}';

  factory _Period.of(bool usesPeriod, Day? from, Day? to, Day? month) {
    final now = today();
    if (!usesPeriod) {
      return _Period(null, null, month == null ? iso(now) : isoMonth(month),
          'As of ${_day(now)}${month == null ? '' : ' · ${ReportsApi.monthShort(month)}'}');
    }
    if (month != null || (from == null && to == null)) {
      final first = month ?? Day.utc(now.year, now.month);
      return _Period(first, lastDayOfMonth(first), isoMonth(first), ReportsApi.monthShort(first));
    }
    if (from != null && to != null && to.isBefore(from)) throw ApiError.badRequest("'to' must not be before 'from'");
    return _Period(from, to, '${from == null ? 'start' : iso(from)}_${iso(to ?? now)}',
        '${from == null ? 'Up to ' : '${_day(from)} - '}${_day(to ?? now)}');
  }
}

/// `yyyy-MM-dd HH:mm` now, in the business time zone.
String generatedStamp() {
  final t = clock().toUtc().add(businessOffset);
  String two(int v) => v.toString().padLeft(2, '0');
  return '${iso(Day.utc(t.year, t.month, t.day))} ${two(t.hour)}:${two(t.minute)}';
}
