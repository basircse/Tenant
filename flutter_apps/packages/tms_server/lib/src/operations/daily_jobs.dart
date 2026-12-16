import 'dart:async';
import 'dart:io';

import '../common/dates.dart';
import '../db/database.dart';
import '../finance/rent_api.dart';
import '../rentals/agreements_api.dart';
import '../util.dart';

/// The nightly work: agreement expiry, this month's rent, overdue marking and reminders.
/// Runs at start-up and then once a day after 00:15 while the server is running. Every step is
/// safe to repeat (status checks and de-duplicated notifications).
class DailyJobs {
  DailyJobs(this.db, this.agreements, this.rent, {this.afterRun});

  final Db db;
  final AgreementsApi agreements;
  final RentApi rent;

  /// Runs after the day's work (the automatic backup).
  final void Function()? afterRun;

  Timer? _timer;
  Day? _lastRun;

  /// Runs now, then checks every minute whether a new day's run is due.
  void start() {
    runOnce();
    _timer = Timer.periodic(const Duration(minutes: 1), (_) {
      final local = clock().toUtc().add(businessOffset);
      final dueToday = local.hour > 0 || local.minute >= 15;
      if (_lastRun != today() && dueToday) runOnce();
    });
  }

  void stop() => _timer?.cancel();

  /// One run in one transaction; a failure is logged and rolled back.
  void runOnce() {
    _lastRun = today();
    if (db.one('SELECT 1 FROM organizations') == null) return;
    try {
      db.transaction(() {
        agreements.refreshStatuses();
        final autoRent = db.scalar('SELECT auto_generate_rent FROM organizations LIMIT 1') == 1;
        if (autoRent) {
          final now = today();
          rent.generate(Day.utc(now.year, now.month), null, null);
        } else {
          rent.refreshStatuses();
        }
      });
    } catch (e, st) {
      stderr.writeln('TMS daily job failed: $e\n$st');
    }
    try {
      afterRun?.call();
    } catch (e, st) {
      stderr.writeln('TMS daily backup failed: $e\n$st');
    }
  }
}
