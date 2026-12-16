import 'package:sqlite3/sqlite3.dart';

import 'schema.dart';

export 'package:sqlite3/sqlite3.dart' show Row;

/// The server's SQLite database. Calls are synchronous: Dart runs one request handler at a time
/// between awaits, so a [transaction] (which never awaits) cannot interleave with another.
class Db {
  Db._(this.raw);

  final Database raw;

  /// Opens (creating if needed) the database file and brings the schema up to date.
  /// [path] `:memory:` gives a throw-away database for tests.
  factory Db.open(String path) {
    final raw = path == ':memory:' ? sqlite3.openInMemory() : sqlite3.open(path);
    raw.execute('PRAGMA foreign_keys = ON');
    if (path != ':memory:') raw.execute('PRAGMA journal_mode = WAL');
    final db = Db._(raw);
    db._migrate();
    return db;
  }

  void _migrate() {
    final current = raw.select('PRAGMA user_version').first.columnAt(0) as int;
    for (var v = current; v < migrations.length; v++) {
      transaction(() {
        raw.execute(migrations[v]);
        raw.execute('PRAGMA user_version = ${v + 1}');
      });
    }
  }

  List<Row> query(String sql, [List<Object?> args = const []]) => raw.select(sql, args);

  Row? one(String sql, [List<Object?> args = const []]) {
    final rows = raw.select(sql, args);
    return rows.isEmpty ? null : rows.first;
  }

  /// The first column of the first row, or null.
  Object? scalar(String sql, [List<Object?> args = const []]) => one(sql, args)?.columnAt(0);

  /// Runs an INSERT / UPDATE / DELETE and returns the number of rows changed.
  int execute(String sql, [List<Object?> args = const []]) {
    raw.execute(sql, args);
    return raw.updatedRows;
  }

  int _depth = 0;

  /// Runs [action] atomically. Nested calls join the outer transaction (savepoints).
  T transaction<T>(T Function() action) {
    final name = 'sp${_depth++}';
    raw.execute(_depth == 1 ? 'BEGIN IMMEDIATE' : 'SAVEPOINT $name');
    try {
      final result = action();
      raw.execute(_depth == 1 ? 'COMMIT' : 'RELEASE $name');
      return result;
    } catch (_) {
      raw.execute(_depth == 1 ? 'ROLLBACK' : 'ROLLBACK TO $name; RELEASE $name');
      rethrow;
    } finally {
      _depth--;
    }
  }

  /// A server-wide setting (token secret etc.).
  String? setting(String key) => scalar('SELECT value FROM server_settings WHERE key = ?', [key]) as String?;

  void setSetting(String key, String value) => execute(
      'INSERT INTO server_settings (key, value) VALUES (?, ?) '
      'ON CONFLICT (key) DO UPDATE SET value = excluded.value',
      [key, value]);

  void close() => raw.dispose();
}
