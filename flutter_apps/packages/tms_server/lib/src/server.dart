import 'dart:convert';
import 'dart:io';

import 'package:shelf/shelf.dart' as shelf;
import 'package:shelf/shelf_io.dart' as shelf_io;
import 'package:sqlite3/sqlite3.dart' show SqliteException;

import 'auth/auth_api.dart';
import 'auth/crypto.dart';
import 'common/activity.dart';
import 'common/files.dart';
import 'db/database.dart';
import 'finance/dashboard_api.dart';
import 'finance/payments_api.dart';
import 'finance/rent_api.dart';
import 'http/api_error.dart';
import 'http/router.dart';
import 'operations/daily_jobs.dart';
import 'operations/expenses_api.dart';
import 'operations/inbox_api.dart';
import 'operations/maintenance_api.dart';
import 'operations/portal_api.dart';
import 'org/org_api.dart';
import 'reports/reports_api.dart';
import 'server_admin.dart';
import 'rentals/agreements_api.dart';
import 'rentals/properties_api.dart';
import 'rentals/tenants_api.dart';
import 'rentals/views.dart';
import 'users/users_api.dart';
import 'util.dart';

/// The TMS API served from this device: the same `/api/...` the cloud server offered, backed by
/// a SQLite file. The admin app on the server phone talks to it at `http://127.0.0.1:<port>`;
/// other phones reach it over Tailscale (or the local Wi-Fi).
class TmsServer {
  TmsServer._(this.db, this.dbPath, this.filesDir) {
    final secret = db.setting('jwt_secret') ?? _newSecret();
    jwt = Jwt(base64.decode(secret));
    audit = Audit(db);
    notifications = Notifications(db);
    auth = AuthApi(db, audit, notifications, jwt);
    router = Router(authenticate: auth.authenticate);
    router.get('/actuator/health', Access.public, (req) => {'status': 'UP'});
    auth.register(router);
    users = UsersApi(db, audit, auth)..register(router);
    OrgApi(db, audit).register(router);

    files = FileStore(filesDir);
    views = Views(db);
    PropertiesApi(db, audit, views).register(router);
    TenantsApi(db, audit, notifications, views, users, files).register(router);
    agreements = AgreementsApi(db, audit, notifications, views)..register(router);
    rent = RentApi(db, audit, notifications, views)..register(router);
    payments = PaymentsApi(db, audit, notifications, views, rent)..register(router);
    DashboardApi(db, views).register(router);

    final expenses = ExpensesApi(db, audit, views)..register(router);
    MaintenanceApi(db, audit, notifications, views, files).register(router);
    InboxApi(db).register(router);
    PortalApi(db, views, payments, files).register(router);
    ReportsApi(db, views, expenses).register(router);
    admin = ServerAdmin(db, dbPath, filesDir)..register(router, () => port ?? 0);
    jobs = DailyJobs(db, agreements, rent, afterRun: admin.dailyBackup);
  }

  /// Opens the database at [dbPath] (`:memory:` for tests); uploaded files go under [filesDir].
  /// A restore staged by the last server run is applied first.
  factory TmsServer.open({required String dbPath, required String filesDir}) {
    if (dbPath != ':memory:') ServerAdmin.applyPendingRestore(dbPath, filesDir);
    return TmsServer._(Db.open(dbPath), dbPath, filesDir);
  }

  final Db db;
  final String dbPath;
  final String filesDir;
  late final ServerAdmin admin;
  late final Jwt jwt;
  late final Audit audit;
  late final Notifications notifications;
  late final AuthApi auth;
  late final UsersApi users;
  late final FileStore files;
  late final Views views;
  late final AgreementsApi agreements;
  late final RentApi rent;
  late final PaymentsApi payments;
  late final DailyJobs jobs;
  late final Router router;
  HttpServer? _http;

  String _newSecret() {
    final secret = base64.encode(randomBytes(32));
    db.setSetting('jwt_secret', secret);
    return secret;
  }

  /// The request handler, also used directly by tests (no socket).
  shelf.Handler get handler => const shelf.Pipeline().addMiddleware(_errors).addHandler(router.call);

  /// Turns unexpected failures into problem responses instead of dropped connections.
  static shelf.Handler _errors(shelf.Handler inner) => (request) async {
        final path = '/${request.url.path}';
        try {
          return await inner(request);
        } on ApiError catch (e) {
          return e.toResponse(path);
        } on SqliteException catch (e) {
          if (e.extendedResultCode & 0xff == 19) {
            // SQLITE_CONSTRAINT: a unique or foreign key rule the checks did not catch first.
            return problem(409, 'The change conflicts with existing data', path: path);
          }
          stderr.writeln('TMS server: $e');
          return problem(500, 'The server had a problem. Please try again.', path: path);
        } catch (e, st) {
          stderr.writeln('TMS server: $e\n$st');
          return problem(500, 'The server had a problem. Please try again.', path: path);
        }
      };

  /// Starts listening on every network interface (Wi-Fi, Tailscale, loopback).
  Future<void> listen({int port = 8980}) async {
    _http = await shelf_io.serve(handler, InternetAddress.anyIPv4, port, shared: true);
    _http!.autoCompress = true;
    jobs.start();
  }

  int? get port => _http?.port;

  Future<void> close() async {
    jobs.stop();
    await _http?.close(force: true);
    _http = null;
    db.close();
  }
}
