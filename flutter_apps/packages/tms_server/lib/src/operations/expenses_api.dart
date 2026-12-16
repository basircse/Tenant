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

/// Property and general expenses (`/api/expenses`).
class ExpensesApi {
  ExpensesApi(this.db, this.audit, this.views);

  final Db db;
  final Audit audit;
  final Views views;

  static const categories = ['Repair & Maintenance', 'Utility', 'Salary', 'Tax', 'Cleaning', 'Security', 'Other'];

  void register(Router r) {
    r.get('/api/expenses/categories', Access.staff, (req) => categories);
    r.get('/api/expenses', Access.staff, (req) {
      final rows = query(Scope(db, req.user), propertyId: req.query['propertyId'], category: req.query['category'],
          from: parseDay(req.query['from']), to: parseDay(req.query['to']));
      return {
        'total': Money.json(rows.fold(0, (a, e) => a + (e['amount'] as int))),
        'items': [for (final e in rows) view(e)],
      };
    });
    r.post('/api/expenses', Access.staff, _create);
    r.put('/api/expenses/{id}', Access.staff, _update);
    r.delete('/api/expenses/{id}', Access.staff, _delete);
  }

  /// Expenses the caller may see, newest first: general ones only for administrators.
  List<Row> query(Scope scope, {String? propertyId, String? category, Day? from, Day? to}) => [
        for (final e in db.query('SELECT * FROM expenses ORDER BY expense_date DESC, created_at DESC'))
          if ((e['property_id'] == null ? scope.properties == null : scope.allows(e['property_id'] as String)) &&
              (propertyId == null || e['property_id'] == propertyId) &&
              (category == null || e['category'] == category) &&
              (from == null || (e['expense_date'] as String).compareTo(iso(from)) >= 0) &&
              (to == null || (e['expense_date'] as String).compareTo(iso(to)) <= 0))
            e,
      ];

  Map<String, Object?> view(Row e) => {
        'id': e['id'],
        'propertyId': e['property_id'],
        'propertyName': views.propertyName(e['property_id']),
        'expenseDate': e['expense_date'],
        'category': e['category'],
        'amount': Money.json(e['amount'] as int),
        'description': e['description'],
      };

  void _checkScope(AuthUser user, Object? propertyId) {
    if (propertyId == null) {
      if (!user.isAdmin) throw ApiError.forbidden('Only administrators manage general expenses');
    } else {
      Scope(db, user).check(propertyId as String);
    }
  }

  Future<Map<String, Object?>> _read(Req req) async {
    final body = await req.json();
    final c = Check(body)
      ..notBlank('category')
      ..size('category', max: 50);
    final amount = c.money('amount', positive: true, required: true);
    final date = c.date('expenseDate');
    c.done();
    final propertyId = c.text('propertyId');
    if (propertyId != null && db.one('SELECT 1 FROM properties WHERE id = ?', [propertyId]) == null) {
      throw ApiError.notFound('Property');
    }
    _checkScope(req.user, propertyId);
    return {
      'property_id': propertyId,
      'expense_date': iso(date ?? today()),
      'category': c.text('category')!.trim(),
      'amount': amount,
      'description': c.text('description'),
    };
  }

  String _details(Map<Object?, Object?> e) => '${e['category']} ${Money.fixed(e['amount'] as int).replaceAll(',', '')}';

  Row _load(Req req) {
    final e = db.one('SELECT * FROM expenses WHERE id = ?', [req.param('id')]) ?? (throw ApiError.notFound('Expense'));
    _checkScope(req.user, e['property_id']);
    return e;
  }

  Future<Object?> _create(Req req) async {
    final f = await _read(req);
    final id = newId();
    db.transaction(() {
      final now = instant();
      db.execute(
          'INSERT INTO expenses (id, org_id, property_id, expense_date, category, amount, description, created_at, updated_at) '
          'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)',
          [id, req.user.orgId, f['property_id'], f['expense_date'], f['category'], f['amount'], f['description'], now, now]);
      audit.log(req.user, 'Created Expense', 'Expense', id, _details(f));
    });
    return Reply.created(view(db.one('SELECT * FROM expenses WHERE id = ?', [id])!));
  }

  Future<Object?> _update(Req req) async {
    final existing = _load(req);
    final f = await _read(req);
    db.transaction(() {
      db.execute(
          'UPDATE expenses SET property_id = ?, expense_date = ?, category = ?, amount = ?, description = ?, updated_at = ? '
          'WHERE id = ?',
          [f['property_id'], f['expense_date'], f['category'], f['amount'], f['description'], instant(), existing['id']]);
      audit.log(req.user, 'Updated Expense', 'Expense', existing['id'] as String, _details(f));
    });
    return view(db.one('SELECT * FROM expenses WHERE id = ?', [existing['id']])!);
  }

  Future<Object?> _delete(Req req) async {
    final e = _load(req);
    db.transaction(() {
      db.execute('DELETE FROM expenses WHERE id = ?', [e['id']]);
      audit.log(req.user, 'Deleted Expense', 'Expense', e['id'] as String, _details(e));
    });
    return Reply.noContent;
  }
}
