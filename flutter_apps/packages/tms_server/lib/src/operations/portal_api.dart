import '../common/files.dart';
import '../db/database.dart';
import '../finance/payments_api.dart';
import '../http/api_error.dart';
import '../http/router.dart';
import '../rentals/views.dart';
import 'maintenance_api.dart';

/// The tenant app's read-only views of the tenant's own records (`/api/me/...`).
/// Maintenance requests are in [MaintenanceApi].
class PortalApi {
  PortalApi(this.db, this.views, this.payments, this.files);

  final Db db;
  final Views views;
  final PaymentsApi payments;
  final FileStore files;

  void register(Router r) {
    r.get('/api/me/home', Access.tenant, _home);
    r.get('/api/me/profile', Access.tenant, (req) => views.tenant(_tenant(req)));
    r.get('/api/me/agreements', Access.tenant, (req) => [for (final a in _agreements(req)) views.agreement(a)]);
    r.get('/api/me/invoices', Access.tenant, (req) => views.invoiceList(_invoices(req)));
    r.get('/api/me/payments', Access.tenant, (req) {
      final rows = db.query('SELECT * FROM payments WHERE tenant_id = ? ORDER BY payment_date DESC, created_at DESC',
          [MaintenanceApi.tenantOf(req.user)]);
      final total = rows.where((p) => p['voided'] == 0).fold(0, (a, p) => a + (p['amount'] as int));
      return {'total': total / 100, 'items': [for (final p in rows) views.payment(p)]};
    });
    r.get('/api/me/payments/{id}/receipt', Access.tenant, (req) => payments.receipt(_payment(req)));
    r.get('/api/me/payments/{id}/receipt.pdf', Access.tenant, (req) => payments.receiptFile(_payment(req)));
    r.get('/api/me/documents', Access.tenant, (req) => [
          for (final d in db.query('SELECT * FROM tenant_documents WHERE tenant_id = ? ORDER BY created_at',
              [MaintenanceApi.tenantOf(req.user)]))
            views.document(d),
        ]);
    r.get('/api/me/documents/{id}/file', Access.tenant, (req) {
      final d = db.one('SELECT * FROM tenant_documents WHERE id = ? AND tenant_id = ?',
              [req.param('id'), MaintenanceApi.tenantOf(req.user)]) ??
          (throw ApiError.notFound('Document'));
      final file = files.open(d['org_id'] as String, d['file_key'] as String?) ?? (throw ApiError.notFound('File'));
      final type = d['content_type'] as String? ?? 'application/octet-stream';
      return FileStore.download(file.readAsBytesSync(), type,
          FileStore.downloadName(d['original_name'] as String?, d['name'] as String, type));
    });
  }

  Row _tenant(Req req) => db.one('SELECT * FROM tenants WHERE id = ?', [MaintenanceApi.tenantOf(req.user)]) ??
      (throw ApiError.notFound('Tenant'));

  List<Row> _agreements(Req req) => db.query(
      "SELECT * FROM agreements WHERE tenant_id = ? AND status <> 'DRAFT' ORDER BY start_date DESC",
      [MaintenanceApi.tenantOf(req.user)]);

  List<Row> _invoices(Req req) => db.query(
      'SELECT * FROM rent_invoices WHERE tenant_id = ? ORDER BY billing_month DESC', [MaintenanceApi.tenantOf(req.user)]);

  Row _payment(Req req) =>
      db.one('SELECT * FROM payments WHERE id = ? AND tenant_id = ?', [req.param('id'), MaintenanceApi.tenantOf(req.user)]) ??
      (throw ApiError.notFound('Payment'));

  Map<String, Object?> _home(Req req) {
    final tenant = _tenant(req);
    final current = _agreements(req).where((a) => a['status'] == 'ACTIVE' || a['status'] == 'EXPIRING').firstOrNull;
    final invoices = _invoices(req);
    final unpaid = invoices.where((i) => Views.isOpen(i['status'])).toList()
      ..sort((a, b) => (a['due_date'] as String).compareTo(b['due_date'] as String));
    final list = views.invoiceList(invoices);
    return {
      'tenant': views.tenant(tenant),
      'currentAgreement': current == null ? null : views.agreement(current),
      'outstanding': list['outstanding'],
      'nextDue': unpaid.isEmpty ? null : views.invoice(unpaid.first),
      'unpaid': [for (final i in unpaid) views.invoice(i)],
      'openMaintenance': db.scalar(
          'SELECT COUNT(*) FROM maintenance_requests WHERE tenant_id = ? AND ${MaintenanceApi.pending}', [tenant['id']]),
    };
  }
}
