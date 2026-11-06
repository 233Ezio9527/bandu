import 'dart:io';
import 'dart:isolate';

import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

import 'schema_version.dart';

/// Preserve a consistent older database (including committed WAL data) before
/// upgrading it. Originals stay in place. This is a migration recovery snapshot,
/// not the full library backup/export feature planned for version one.
Future<String?> snapshotBeforeUpgrade(String databasePath) => Isolate.run(() {
  final file = File(databasePath);
  if (!file.existsSync()) return null;
  final database = sqlite3.open(databasePath);
  try {
    database.execute('PRAGMA busy_timeout=5000');
    final version =
        database.select('PRAGMA user_version').single.values.single as int;
    if (version > readerSchemaVersion) {
      throw StateError('此书库需要更新版本的伴读，未执行降级或修改');
    }
    if (version < 1 || version >= readerSchemaVersion) return null;
    database.execute('PRAGMA cache_size=-8192');
    database.execute('PRAGMA temp_store=FILE');
    final directory = Directory(p.join(file.parent.path, 'migration-backups'))
      ..createSync(recursive: true);
    final snapshot = p.join(
      directory.path,
      'reader-v$version-${DateTime.now().microsecondsSinceEpoch}.sqlite',
    );
    database.execute('VACUUM INTO ?', [snapshot]);
    return snapshot;
  } finally {
    database.close();
  }
});
