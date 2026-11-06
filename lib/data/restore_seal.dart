import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

import 'content_removal_schema.dart';
import 'restore_paths.dart';

void _check(String path) {
  if (path.isNotEmpty && File(path).existsSync()) {
    throw const FormatException('恢复验证已取消');
  }
}

class _Digest implements Sink<Digest> {
  Digest? value;
  @override
  void add(Digest data) => value = data;
  @override
  void close() {}
}

String _q(String name) => '"${name.replaceAll('"', '""')}"';

String _normalSql(String value) => value
    .replaceFirst(
      RegExp(r'^CREATE\s+TRIGGER\s+IF\s+NOT\s+EXISTS\s+', caseSensitive: false),
      'CREATE TRIGGER ',
    )
    .replaceAll(RegExp(r'\s+'), ' ')
    .trim();

/// Only exact canonical guard SQL is tolerated when a trusted ReaderStore
/// opens a preview before activation. An arbitrary trigger with a known name
/// is rejected, and all other schema objects participate in the digest.
void validateRestoreExecutableSchema(Database db) {
  final guards = contentRemovalTriggerStatements();
  for (final row in db.select(
    "SELECT type,name,sql FROM sqlite_master WHERE type IN ('trigger','view')",
  )) {
    final expected = guards[row['name']];
    if (row['type'] != 'trigger' ||
        expected == null ||
        row['sql'] is! String ||
        _normalSql(row['sql'] as String) != _normalSql(expected)) {
      throw const FormatException('恢复的数据库包含未经验证的执行规则');
    }
  }
}

Iterable<Map<String, Object?>> _rows(
  Database db,
  String table,
  String cancel,
) sync* {
  final schema =
      db.select(
            'SELECT sql FROM sqlite_master WHERE name=? AND type=\'table\'',
            [table],
          ).single['sql']
          as String;
  final without = schema.toUpperCase().contains('WITHOUT ROWID');
  final keys = without
      ? (db
                .select('PRAGMA table_info(${_q(table)})')
                .where((r) => (r['pk'] as int) > 0)
                .toList()
              ..sort((a, b) => (a['pk'] as int).compareTo(b['pk'] as int)))
            .map((r) => r['name'] as String)
            .toList()
      : ['rowid'];
  List<Object?>? after;
  while (true) {
    _check(cancel);
    final names = keys.map(_q).join(',');
    final condition = after == null
        ? ''
        : ' WHERE ($names)>(${List.filled(keys.length, '?').join(',')})';
    final result = db.select(
      'SELECT ${without ? '' : 'rowid AS __seal_rowid__,'}* FROM ${_q(table)}$condition ORDER BY $names LIMIT 1',
      after ?? [],
    );
    if (result.isEmpty) return;
    final row = Map<String, Object?>.from(result.single);
    after = without
        ? [for (final key in keys) row[key]]
        : [row.remove('__seal_rowid__')];
    yield row;
  }
}

String _database(Database db, String cancel) {
  validateRestoreExecutableSchema(db);
  final result = _Digest();
  final sink = sha256.startChunkedConversion(result);
  void text(String value) {
    sink.add(utf8.encode('${value.length}:'));
    for (var start = 0; start < value.length; start += 2048) {
      _check(cancel);
      final end = (start + 2048).clamp(0, value.length);
      final bytes = ByteData((end - start) * 2);
      for (var i = start; i < end; i++) {
        bytes.setUint16((i - start) * 2, value.codeUnitAt(i), Endian.little);
      }
      sink.add(bytes.buffer.asUint8List());
    }
  }

  try {
    text('${db.select('PRAGMA user_version').single.values.single}');
    for (final schema in db.select(
      "SELECT type,name,sql FROM sqlite_master WHERE name NOT LIKE 'sqlite_%' ORDER BY type,name",
    )) {
      _check(cancel);
      // The validator above compared these definitions against trusted app SQL.
      if (schema['type'] == 'trigger') continue;
      text('${schema['type']}');
      text('${schema['name']}');
      text('${schema['sql']}');
      if (schema['type'] != 'table' ||
          (schema['sql'] as String).toUpperCase().contains('VIRTUAL TABLE')) {
        continue;
      }
      for (final row in _rows(db, schema['name'] as String, cancel)) {
        sink.add([255]);
        for (final entry in row.entries) {
          text(entry.key);
          final value = entry.value;
          if (value is Uint8List) {
            text('blob:${value.length}');
            for (var i = 0; i < value.length; i += 8192) {
              _check(cancel);
              sink.add(
                Uint8List.sublistView(
                  value,
                  i,
                  (i + 8192).clamp(0, value.length),
                ),
              );
            }
          } else {
            text('${value.runtimeType}:$value');
          }
        }
      }
    }
  } finally {
    sink.close();
  }
  return '${result.value}';
}

String _file(File file, String cancel) {
  verifyRestorePath(file.path);
  if (FileSystemEntity.typeSync(file.path, followLinks: false) !=
      FileSystemEntityType.file) {
    throw const FormatException('恢复文件不完整或包含链接');
  }
  final input = file.openSync(), result = _Digest();
  final sink = sha256.startChunkedConversion(result);
  try {
    while (true) {
      _check(cancel);
      final bytes = input.readSync(65536);
      if (bytes.isEmpty) break;
      sink.add(bytes);
    }
  } finally {
    input.closeSync();
    sink.close();
  }
  return '${result.value}';
}

/// Seals committed database values and every prepared managed file with
/// bounded payload reads. SQLite WAL/checkpoints and exact trusted guard
/// installation do not change this logical seal; unknown SQL never qualifies.
String sealRestoredLibrarySync(String directory, {String cancelPath = ''}) {
  _check(cancelPath);
  verifyRestorePath(directory);
  final root = Directory(directory);
  final database = p.join(directory, 'reader.sqlite');
  verifyRestorePath(database);
  if (FileSystemEntity.typeSync(directory, followLinks: false) !=
          FileSystemEntityType.directory ||
      FileSystemEntity.typeSync(database, followLinks: false) !=
          FileSystemEntityType.file) {
    throw const FormatException('恢复目录或数据库不完整');
  }
  final files = <List<String>>[];
  final marker = File(p.join(directory, 'validated.json'));
  verifyRestorePath(marker.path);
  if (!marker.existsSync() || marker.lengthSync() > 16384) {
    throw const FormatException('恢复校验标记缺失或过大');
  }
  for (final entity in root.listSync(followLinks: false)) {
    _check(cancelPath);
    verifyRestorePath(entity.path);
    final name = p.basename(entity.path);
    if (entity is Directory &&
        ['originals', 'covers', 'secrets'].contains(name)) {
      for (final file in entity.listSync(followLinks: false)) {
        if (file is! File) throw const FormatException('恢复资源包含非普通文件');
        files.add([
          p.relative(file.path, from: directory),
          _file(file, cancelPath),
        ]);
      }
    } else if (entity is File &&
        ['validated.json', 'credentials.bin'].contains(name)) {
      files.add([name, _file(entity, cancelPath)]);
    } else if (entity is! File ||
        ![
          'reader.sqlite',
          'reader.sqlite-wal',
          'reader.sqlite-shm',
          'reader.sqlite-journal',
        ].contains(name)) {
      throw const FormatException('恢复目录包含未经验证的文件');
    }
  }
  files.sort((a, b) => a[0].compareTo(b[0]));
  final db = sqlite3.open(database, mode: OpenMode.readOnly);
  try {
    db.execute('PRAGMA busy_timeout=5000');
    db.execute('PRAGMA trusted_schema=OFF');
    db.execute('PRAGMA cache_size=-8192');
    db.execute('PRAGMA temp_store=FILE');
    db.execute('BEGIN');
    if (db.select('PRAGMA quick_check').any((r) => r.values.single != 'ok') ||
        db.select('PRAGMA foreign_key_check').isNotEmpty) {
      throw const FormatException('恢复的数据库关系不完整');
    }
    return '${sha256.convert(utf8.encode(jsonEncode([_database(db, cancelPath), files])))}';
  } finally {
    db.close();
  }
}

Future<String> sealRestoredLibrary(
  String directory, {
  bool Function()? cancelled,
}) async {
  if (cancelled?.call() == true) throw const FormatException('恢复验证已取消');
  final control = await Directory.systemTemp.createTemp('bandu-restore-seal-');
  final cancel = p.join(control.path, 'cancel');
  verifyRestorePath(cancel);
  final timer = Timer.periodic(const Duration(milliseconds: 50), (_) {
    if (cancelled?.call() == true) File(cancel).writeAsStringSync('cancel');
  });
  try {
    final result = await _sealWorker(directory, cancel);
    if (cancelled?.call() == true) throw const FormatException('恢复验证已取消');
    return result;
  } finally {
    timer.cancel();
    await control.delete(recursive: true);
  }
}

Future<String> _sealWorker(String directory, String cancel) =>
    Isolate.run(() => sealRestoredLibrarySync(directory, cancelPath: cancel));
