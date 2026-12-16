import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart' show sqlite3;

import 'common/dates.dart';
import 'common/files.dart';
import 'db/database.dart';
import 'db/schema.dart';
import 'http/api_error.dart';
import 'http/router.dart';
import 'util.dart';

/// Backups, restore and the server's own status, for the administrator on the server phone
/// (`/api/server/...`).
///
/// A backup is a zip: `backup.json` (format, time, business), `tms.db` (a consistent copy made
/// with `VACUUM INTO`) and `files/...` (uploaded documents and photos). A restore is staged in
/// `restore-pending/` and applied the next time the server opens the database, so the host
/// restarts the server after a restore ([onRestoreStaged]).
class ServerAdmin {
  ServerAdmin(this.db, this.dbPath, this.filesDir);

  final Db db;
  final String dbPath;
  final String filesDir;

  /// Called after a restore has been staged; the host should close and reopen the server.
  void Function()? onRestoreStaged;

  bool get _onDisk => dbPath != ':memory:';
  String get dataDir => p.dirname(dbPath);
  String get backupsDir => p.join(dataDir, 'backups');

  static const keepBackups = 7;
  static const maxRestoreBytes = 1024 * 1024 * 1024;

  void register(Router r, int Function() port) {
    r.get('/api/server/info', Access.admin, (req) async => info(port()));
    r.get('/api/server/backup', Access.admin, (req) {
      final bytes = backup();
      return FileStore.download(bytes, 'application/zip', 'tms-backup-${iso(today())}.zip');
    });
    r.post('/api/server/restore', Access.admin, (req) async {
      final upload = await FileStore.read(req, limit: maxRestoreBytes);
      stageRestore(upload.bytes);
      // Let this response reach the app before the server restarts.
      Future<void>.delayed(const Duration(milliseconds: 500), () => onRestoreStaged?.call());
      return const Reply(202, {
        'message': 'Backup restored. The server is restarting; sign in again in a few seconds.',
      });
    });
  }

  /// Where other phones can reach this server: the Tailscale address (100.64.0.0/10) first,
  /// then local network addresses.
  static Future<Map<String, Object?>> addresses(int port) async {
    final tailscale = <String>[], local = <String>[];
    try {
      for (final ni in await NetworkInterface.list(type: InternetAddressType.IPv4)) {
        for (final a in ni.addresses) {
          final parts = a.address.split('.').map(int.parse).toList();
          if (parts[0] == 100 && parts[1] >= 64 && parts[1] < 128) {
            tailscale.add('http://${a.address}:$port');
          } else if (!a.isLoopback) {
            local.add('http://${a.address}:$port');
          }
        }
      }
    } on SocketException {
      // No network permission or interfaces: report none.
    }
    return {'tailscale': tailscale, 'local': local};
  }

  Future<Map<String, Object?>> info(int port) async {
    final backups = _backupFiles();
    return {
      'port': port,
      ...await addresses(port),
      'databaseBytes': _onDisk && File(dbPath).existsSync() ? File(dbPath).lengthSync() : null,
      'files': Directory(filesDir).existsSync()
          ? Directory(filesDir).listSync(recursive: true).whereType<File>().length
          : 0,
      'lastBackup': backups.isEmpty ? null : instant(backups.first.lastModifiedSync()),
      'backups': [for (final f in backups) p.basename(f.path)],
    };
  }

  // ---------------------------------------------------------------- Backup

  Uint8List backup() {
    final tmp = Directory.systemTemp.createTempSync('tms-backup');
    try {
      final copy = p.join(tmp.path, 'tms.db');
      db.raw.execute('VACUUM INTO ?', [copy]);
      final org = db.scalar('SELECT name FROM organizations LIMIT 1');
      final archive = Archive()
        ..addFile(ArchiveFile.string('backup.json',
            jsonEncode({'format': 1, 'createdAt': instant(), 'organization': org, 'schema': migrations.length})))
        ..addFile(ArchiveFile.bytes('tms.db', File(copy).readAsBytesSync()));
      final files = Directory(filesDir);
      if (files.existsSync()) {
        for (final f in files.listSync(recursive: true).whereType<File>()) {
          final rel = p.relative(f.path, from: filesDir).replaceAll('\\', '/');
          archive.addFile(ArchiveFile.bytes('files/$rel', f.readAsBytesSync()));
        }
      }
      return ZipEncoder().encodeBytes(archive);
    } finally {
      tmp.deleteSync(recursive: true);
    }
  }

  List<File> _backupFiles() {
    final dir = Directory(backupsDir);
    if (!_onDisk || !dir.existsSync()) return [];
    return dir.listSync().whereType<File>().where((f) => f.path.endsWith('.zip')).toList()
      ..sort((a, b) => p.basename(b.path).compareTo(p.basename(a.path)));
  }

  /// Today's automatic backup in `backups/` (once a day), keeping the newest [keepBackups].
  void dailyBackup() {
    if (!_onDisk) return;
    final dir = Directory(backupsDir)..createSync(recursive: true);
    final file = File(p.join(dir.path, 'tms-backup-${iso(today())}.zip'));
    if (!file.existsSync()) {
      final tmp = File('${file.path}.part')..writeAsBytesSync(backup(), flush: true);
      tmp.renameSync(file.path);
    }
    for (final old in _backupFiles().skip(keepBackups)) {
      old.deleteSync();
    }
  }

  // ---------------------------------------------------------------- Restore

  static String pendingDir(String dbPath) => p.join(p.dirname(dbPath), 'restore-pending');

  /// Checks a backup zip and unpacks it into `restore-pending/`, ready for [applyPendingRestore].
  void stageRestore(List<int> zipBytes) {
    if (!_onDisk) throw ApiError.badRequest('This server keeps no files to restore into');
    Archive archive;
    try {
      archive = ZipDecoder().decodeBytes(zipBytes);
    } catch (_) {
      throw ApiError(400, 'This is not a TMS backup file', code: 'BACKUP_INVALID');
    }
    final meta = archive.findFile('backup.json');
    final dbFile = archive.findFile('tms.db');
    Map<String, Object?>? info;
    try {
      info = meta == null ? null : jsonDecode(utf8.decode(meta.content)) as Map<String, Object?>;
    } catch (_) {}
    if (info == null || info['format'] != 1 || dbFile == null) {
      throw ApiError(400, 'This is not a TMS backup file', code: 'BACKUP_INVALID');
    }
    if ((info['schema'] as int? ?? 0) > migrations.length) {
      throw ApiError(400, 'This backup comes from a newer version of the app. Update the app first.',
          code: 'BACKUP_NEWER');
    }

    final pending = Directory(pendingDir(dbPath));
    if (pending.existsSync()) pending.deleteSync(recursive: true);
    pending.createSync(recursive: true);
    try {
      final staged = File(p.join(pending.path, 'tms.db'))..writeAsBytesSync(dbFile.content, flush: true);
      // It must be a database with a business in it.
      final check = sqlite3.open(staged.path);
      try {
        check.select('SELECT name FROM organizations LIMIT 1');
      } catch (_) {
        throw ApiError(400, 'This is not a TMS backup file', code: 'BACKUP_INVALID');
      } finally {
        check.dispose();
      }
      for (final f in archive.files) {
        if (!f.isFile || !f.name.startsWith('files/')) continue;
        final rel = f.name.substring('files/'.length);
        if (rel.isEmpty || rel.split('/').any((s) => s.isEmpty || s == '.' || s == '..')) continue;
        final out = File(p.join(pending.path, 'files', p.joinAll(rel.split('/'))));
        out.parent.createSync(recursive: true);
        out.writeAsBytesSync(f.content);
      }
      File(p.join(pending.path, 'READY')).writeAsStringSync(instant());
    } catch (_) {
      pending.deleteSync(recursive: true);
      rethrow;
    }
  }

  /// Swaps in a staged restore before the database is opened. The replaced data is kept in
  /// `before-restore/` until the next restore.
  static void applyPendingRestore(String dbPath, String filesDir) {
    final pending = Directory(pendingDir(dbPath));
    if (!File(p.join(pending.path, 'READY')).existsSync()) return;
    final keep = Directory(p.join(p.dirname(dbPath), 'before-restore'));
    if (keep.existsSync()) keep.deleteSync(recursive: true);
    keep.createSync(recursive: true);
    for (final suffix in ['', '-wal', '-shm']) {
      final f = File('$dbPath$suffix');
      if (f.existsSync()) f.renameSync(p.join(keep.path, 'tms.db$suffix'));
    }
    final files = Directory(filesDir);
    if (files.existsSync()) files.renameSync(p.join(keep.path, 'files'));
    File(p.join(pending.path, 'tms.db')).renameSync(dbPath);
    final stagedFiles = Directory(p.join(pending.path, 'files'));
    if (stagedFiles.existsSync()) {
      stagedFiles.renameSync(filesDir);
    } else {
      Directory(filesDir).createSync(recursive: true);
    }
    pending.deleteSync(recursive: true);
  }
}
