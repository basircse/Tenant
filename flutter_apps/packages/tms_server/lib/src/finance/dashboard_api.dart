import '../common/dates.dart';
import '../common/money.dart';
import '../common/scope.dart';
import '../db/database.dart';
import '../http/router.dart';
import '../rentals/properties_api.dart';
import '../rentals/views.dart';

/// Headline figures for the caller's properties (`/api/dashboard`).
class DashboardApi {
  DashboardApi(this.db, this.views);

  final Db db;
  final Views views;

  void register(Router r) => r.get('/api/dashboard', Access.staff, (req) => build(Scope(db, req.user)));

  Map<String, Object?> build(Scope scope) {
    bool inScope(Row r) => scope.allows(r['property_id'] as String);
    final now = today();
    final month = Day.utc(now.year, now.month);

    final properties = db.query('SELECT id FROM properties').where((p) => scope.allows(p['id'] as String)).length;
    final units = db.query("SELECT * FROM units WHERE status <> 'INACTIVE'").where(inScope).toList();
    final occupied = units.where((u) => u['status'] == 'OCCUPIED').length;
    final vacant = units.where((u) => u['status'] == 'AVAILABLE').length;
    final current = db.query('SELECT * FROM agreements WHERE $currentAgreement').where(inScope).toList();
    final invoices = db.query("SELECT * FROM rent_invoices WHERE status <> 'CANCELLED'").where(inScope).toList();
    final thisMonth = invoices.where((i) => i['billing_month'] == iso(month));

    int sum(Iterable<Row> rows, int Function(Row) f) => rows.fold(0, (a, r) => a + f(r));
    final expiring = current.where((a) => a['status'] == 'EXPIRING').toList()
      ..sort((a, b) => (a['end_date'] as String).compareTo(b['end_date'] as String));
    final overdue = invoices.where((i) => i['status'] == 'OVERDUE').toList()
      ..sort((a, b) => Views.dueOf(b).compareTo(Views.dueOf(a)));

    return {
      'properties': properties,
      'units': units.length,
      'occupied': occupied,
      'vacant': vacant,
      'occupancyPercent': units.isEmpty ? 0 : PropertiesApi.percent(occupied, units.length),
      'activeTenants': {for (final a in current) a['tenant_id']}.length,
      'month': isoMonth(month),
      'expectedRent': Money.json(sum(thisMonth, Views.totalOf)),
      'collectedRent': Money.json(sum(thisMonth, (i) => i['paid_amount'] as int)),
      'outstandingRent': Money.json(sum(invoices.where((i) => Views.isOpen(i['status'])), Views.dueOf)),
      'pendingMaintenance': db
          .query("SELECT property_id FROM maintenance_requests WHERE status NOT IN ('COMPLETED', 'CLOSED')")
          .where(inScope)
          .length,
      'expiringAgreements': expiring.length,
      'expiringSoon': [
        for (final a in expiring.take(5))
          {
            'agreementId': a['id'],
            'code': a['code'],
            'tenantName': views.tenantName(a['tenant_id']),
            'propertyName': views.propertyName(a['property_id']),
            'unitNo': views.unitNo(a['unit_id']),
            'endDate': a['end_date'],
            'daysLeft': daysBetween(now, dayOf(a['end_date'] as String)),
          },
      ],
      'topOverdue': [
        for (final i in overdue.take(5))
          {
            'invoiceId': i['id'],
            'code': i['code'],
            'tenantName': views.tenantName(i['tenant_id']),
            'propertyName': views.propertyName(i['property_id']),
            'unitNo': views.unitNo(i['unit_id']),
            'billingMonth': i['billing_month'],
            'dueAmount': Money.json(Views.dueOf(i)),
            'daysOverdue': Views.daysOverdue(i),
          },
      ],
      'trend': [
        for (var back = 5; back >= 0; back--)
          () {
            final m = iso(addMonths(month, -back));
            final rows = invoices.where((i) => i['billing_month'] == m);
            return {
              'month': m.substring(0, 7),
              'billed': Money.json(sum(rows, Views.totalOf)),
              'collected': Money.json(sum(rows, (i) => i['paid_amount'] as int)),
            };
          }(),
      ],
    };
  }
}
