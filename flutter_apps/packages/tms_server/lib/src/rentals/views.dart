import '../common/dates.dart';
import '../common/money.dart';
import '../db/database.dart';

const currentAgreement = "status IN ('ACTIVE', 'EXPIRING')";
const openInvoice = "status IN ('PENDING', 'PARTIALLY_PAID', 'OVERDUE')";

/// The JSON shapes of rentals and finance records, as the cloud server sent them.
class Views {
  Views(this.db);

  final Db db;

  String? _name(String table, String column, Object? id) =>
      id == null ? null : db.scalar('SELECT $column FROM $table WHERE id = ?', [id]) as String?;

  String? propertyName(Object? id) => _name('properties', 'name', id);
  String? unitNo(Object? id) => _name('units', 'unit_no', id);
  String? tenantName(Object? id) => _name('tenants', 'name', id);

  String currency() => db.scalar('SELECT currency FROM organizations LIMIT 1') as String? ?? '৳';

  static int chargesTotal(Row r, [String rent = 'monthly_rent']) =>
      (r[rent] as int) + (r['service_charge'] as int) + (r['utility_charge'] as int) + (r['other_charge'] as int);

  // ---------------------------------------------------------------- Properties & units

  Map<String, Object?> property(Row p) {
    final counts = db.one(
        "SELECT COUNT(*) AS n, SUM(status = 'OCCUPIED') AS occ, SUM(status = 'AVAILABLE') AS vac "
        'FROM units WHERE property_id = ?',
        [p['id']])!;
    return {
      'id': p['id'],
      'code': p['code'],
      'name': p['name'],
      'type': p['type'],
      'address': p['address'],
      'city': p['city'],
      'ownerName': p['owner_name'],
      'contactNumber': p['contact_number'],
      'floors': p['floors'],
      'description': p['description'],
      'status': p['status'],
      'units': counts['n'],
      'occupied': counts['occ'] ?? 0,
      'vacant': counts['vac'] ?? 0,
    };
  }

  Map<String, Object?> unit(Row u) {
    final current = db.one(
        'SELECT id, tenant_id FROM agreements WHERE unit_id = ? AND $currentAgreement LIMIT 1', [u['id']]);
    return {
      'id': u['id'],
      'code': u['code'],
      'propertyId': u['property_id'],
      'propertyName': propertyName(u['property_id']),
      'floor': u['floor'],
      'unitNo': u['unit_no'],
      'unitType': u['unit_type'],
      'size': u['size'],
      'monthlyRent': Money.json(u['monthly_rent'] as int),
      'serviceCharge': Money.json(u['service_charge'] as int),
      'utilityCharge': Money.json(u['utility_charge'] as int),
      'otherCharge': Money.json(u['other_charge'] as int),
      'totalMonthly': Money.json(chargesTotal(u)),
      'securityDeposit': Money.json(u['security_deposit'] as int),
      'status': u['status'],
      'currentAgreementId': current?['id'],
      'currentTenantId': current?['tenant_id'],
      'currentTenantName': tenantName(current?['tenant_id']),
    };
  }

  /// Units of a property in floor, then unit number order.
  List<Row> unitsOf(String propertyId) => db.query(
      'SELECT * FROM units WHERE property_id = ? ORDER BY floor COLLATE NOCASE, unit_no COLLATE NOCASE', [propertyId]);

  // ---------------------------------------------------------------- Tenants

  Map<String, Object?> tenant(Row t) {
    final a = db.one('SELECT * FROM agreements WHERE tenant_id = ? AND $currentAgreement LIMIT 1', [t['id']]);
    return {
      'id': t['id'],
      'code': t['code'],
      'name': t['name'],
      'mobile': t['mobile'],
      'email': t['email'],
      'nid': t['nid'],
      'dateOfBirth': t['date_of_birth'],
      'presentAddress': t['present_address'],
      'emergencyContact': t['emergency_contact'],
      'occupation': t['occupation'],
      'status': t['status'],
      'createdAt': t['created_at'],
      'currentUnit': a == null
          ? null
          : {
              'agreementId': a['id'],
              'unitId': a['unit_id'],
              'unitNo': unitNo(a['unit_id']),
              'propertyId': a['property_id'],
              'propertyName': propertyName(a['property_id']),
              'monthlyTotal': Money.json(chargesTotal(a)),
              'endDate': a['end_date'],
            },
      'outstanding': Money.json(outstanding(t['id'] as String)),
    };
  }

  int outstanding(String tenantId) {
    var sum = 0;
    for (final inv in db.query('SELECT * FROM rent_invoices WHERE tenant_id = ? AND $openInvoice', [tenantId])) {
      sum += dueOf(inv);
    }
    return sum;
  }

  Map<String, Object?> document(Row d) => {
        'id': d['id'],
        'name': d['name'],
        'docType': d['doc_type'],
        'reference': d['reference'],
        'addedAt': d['created_at'],
        'hasFile': d['file_key'] != null,
        'contentType': d['content_type'],
        'sizeBytes': d['size_bytes'],
      };

  // ---------------------------------------------------------------- Agreements

  Map<String, Object?> agreement(Row a) {
    final current = a['status'] == 'ACTIVE' || a['status'] == 'EXPIRING';
    return {
      'id': a['id'],
      'code': a['code'],
      'tenantId': a['tenant_id'],
      'tenantName': tenantName(a['tenant_id']),
      'unitId': a['unit_id'],
      'unitNo': unitNo(a['unit_id']),
      'propertyId': a['property_id'],
      'propertyName': propertyName(a['property_id']),
      'startDate': a['start_date'],
      'endDate': a['end_date'],
      'daysRemaining': current ? daysBetween(today(), dayOf(a['end_date'] as String)) : null,
      'monthlyRent': Money.json(a['monthly_rent'] as int),
      'serviceCharge': Money.json(a['service_charge'] as int),
      'utilityCharge': Money.json(a['utility_charge'] as int),
      'otherCharge': Money.json(a['other_charge'] as int),
      'totalMonthly': Money.json(chargesTotal(a)),
      'securityDeposit': Money.json(a['security_deposit'] as int),
      'advanceAmount': Money.json(a['advance_amount'] as int),
      'dueDay': a['due_day'],
      'documentRef': a['document_ref'],
      'terms': a['terms'],
      'status': a['status'],
      'renewedFromId': a['renewed_from_id'],
      'terminatedOn': a['terminated_on'],
      'terminationReason': a['termination_reason'],
    };
  }

  // ---------------------------------------------------------------- Invoices

  static int totalOf(Row inv) => chargesTotal(inv, 'rent_amount');

  static int dueOf(Row inv) {
    if (inv['status'] == 'CANCELLED') return 0;
    final due = totalOf(inv) - (inv['paid_amount'] as int);
    return due < 0 ? 0 : due;
  }

  static bool isOpen(Object? status) => status == 'PENDING' || status == 'PARTIALLY_PAID' || status == 'OVERDUE';

  static int daysOverdue(Row inv) {
    if (!isOpen(inv['status'])) return 0;
    final late = daysBetween(dayOf(inv['due_date'] as String), today());
    return late > 0 ? late : 0;
  }

  Map<String, Object?> invoice(Row i) => {
        'id': i['id'],
        'code': i['code'],
        'tenantId': i['tenant_id'],
        'tenantName': tenantName(i['tenant_id']),
        'agreementId': i['agreement_id'],
        'unitId': i['unit_id'],
        'unitNo': unitNo(i['unit_id']),
        'propertyId': i['property_id'],
        'propertyName': propertyName(i['property_id']),
        'billingMonth': i['billing_month'],
        'dueDate': i['due_date'],
        'rentAmount': Money.json(i['rent_amount'] as int),
        'serviceCharge': Money.json(i['service_charge'] as int),
        'utilityCharge': Money.json(i['utility_charge'] as int),
        'otherCharge': Money.json(i['other_charge'] as int),
        'totalAmount': Money.json(totalOf(i)),
        'paidAmount': Money.json(i['paid_amount'] as int),
        'dueAmount': Money.json(dueOf(i)),
        'daysOverdue': daysOverdue(i),
        'status': i['status'],
        'cancelReason': i['cancel_reason'],
      };

  /// `{totalBilled, collected, outstanding, items}`; the totals leave out cancelled invoices.
  Map<String, Object?> invoiceList(List<Row> items) {
    var billed = 0, collected = 0, outstanding = 0;
    for (final i in items) {
      if (i['status'] == 'CANCELLED') continue;
      billed += totalOf(i);
      collected += i['paid_amount'] as int;
      outstanding += dueOf(i);
    }
    return {
      'totalBilled': Money.json(billed),
      'collected': Money.json(collected),
      'outstanding': Money.json(outstanding),
      'items': [for (final i in items) invoice(i)],
    };
  }

  Map<String, Object?> invoiceDetail(Row i) => {
        'invoice': invoice(i),
        'payments': [
          for (final p in db.query(
              'SELECT * FROM payments WHERE invoice_id = ? ORDER BY payment_date, created_at', [i['id']]))
            {
              'id': p['id'],
              'receiptNo': p['receipt_no'],
              'paymentDate': p['payment_date'],
              'amount': Money.json(p['amount'] as int),
              'method': p['method'],
              'referenceNo': p['reference_no'],
              'voided': p['voided'] == 1,
            },
        ],
      };

  // ---------------------------------------------------------------- Payments

  Map<String, Object?> payment(Row p) {
    final inv = db.one('SELECT code, billing_month FROM rent_invoices WHERE id = ?', [p['invoice_id']]);
    return {
      'id': p['id'],
      'code': p['code'],
      'receiptNo': p['receipt_no'],
      'invoiceId': p['invoice_id'],
      'invoiceCode': inv?['code'],
      'billingMonth': inv?['billing_month'],
      'tenantId': p['tenant_id'],
      'tenantName': tenantName(p['tenant_id']),
      'unitId': p['unit_id'],
      'unitNo': unitNo(p['unit_id']),
      'propertyId': p['property_id'],
      'propertyName': propertyName(p['property_id']),
      'paymentDate': p['payment_date'],
      'amount': Money.json(p['amount'] as int),
      'method': p['method'],
      'referenceNo': p['reference_no'],
      'remarks': p['remarks'],
      'recordedBy': p['recorded_by'],
      'voided': p['voided'] == 1,
      'voidReason': p['void_reason'],
    };
  }
}
