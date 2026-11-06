import 'dart:async';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

import 'restore_paths.dart';

/// A separate SQLite write transaction protects managed originals and covers
/// while a consistent backup is copied. It never locks reader.sqlite or adds
/// portable library data. SQLite coordinates independent connections, isolates
/// and processes, including Windows path aliases and case-insensitive names.
///
/// There are no durable owner rows or expiry times: closing the connection or
/// process releases the operating-system lock. Keep this fixed sidecar file;
/// unlinking/replacing a lock file could split ownership between two inodes.
class LibraryFileLease {
  LibraryFileLease._(this._database);
  Database? _database;

  void close() {
    final database = _database;
    if (database == null) return;
    _database = null;
    try {
      database.execute('ROLLBACK');
    } finally {
      database.close();
    }
  }
}

/// Cleanup is best-effort: a busy backup leaves deletion intents queued for a
/// later explicit cleanup instead of blocking the UI or deleting snapshot files.
LibraryFileLease? tryLockLibraryFiles(Directory root) {
  final path = p.join(
    p.normalize(p.absolute(root.path)),
    'library-files.sqlite',
  );
  verifyRestorePath(path);
  final database = sqlite3.open(path);
  try {
    database.execute('PRAGMA busy_timeout=0');
    database.execute('BEGIN IMMEDIATE');
    return LibraryFileLease._(database);
  } on SqliteException catch (error) {
    database.close();
    if (error.resultCode == 5 || error.resultCode == 6) return null;
    rethrow;
  } catch (_) {
    database.close();
    rethrow;
  }
}

/// Backups reserve the files before taking their database snapshot. Waiting is
/// asynchronous and bounded; a nested caller cannot deadlock indefinitely.
Future<LibraryFileLease> lockLibraryFiles(
  Directory root, {
  Duration waitLimit = const Duration(seconds: 30),
  bool Function()? cancelled,
}) async {
  final watch = Stopwatch()..start();
  while (true) {
    if (cancelled?.call() == true) throw StateError('文件保护等待已取消');
    final lease = tryLockLibraryFiles(root);
    if (lease != null) return lease;
    if (watch.elapsed >= waitLimit) {
      throw StateError('书库文件正在备份或清理，请稍后重试');
    }
    await Future<void>.delayed(const Duration(milliseconds: 25));
  }
}
