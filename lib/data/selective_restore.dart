import 'dart:async';
import 'dart:convert';
import 'dart:developer' as developer;
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

import '../core/draft_write_queue.dart';
import 'library_backup.dart';
import 'library_file_lease.dart';
import 'reader_store.dart';
import 'restore_identity_map.dart';
import 'content_removal_schema.dart';
import 'restore_paths.dart';
import 'restore_usage.dart';
import 'restore_seal.dart';
import 'reply_draft_normalization.dart';

enum RestoreAction { skip, copy, replace }

class RestoreDecision {
  const RestoreDecision({
    required this.familyId,
    required this.action,
    this.targetFamilyId,
  });
  final int familyId;
  final RestoreAction action;
  final int? targetFamilyId;
}

class RestoreFamily {
  const RestoreFamily({
    required this.id,
    required this.currentBookId,
    required this.sourceVersions,
    required this.title,
    required this.removed,
  });
  final int id, currentBookId, sourceVersions;
  final String title;
  final bool removed;
}

class RestoreCatalog {
  const RestoreCatalog({
    required this.incoming,
    required this.local,
    required this.backupDigest,
  });
  final List<RestoreFamily> incoming, local;
  final String backupDigest;
}

class RestoreReview {
  const RestoreReview({
    required this.catalog,
    required this.decisions,
    required this.blockers,
    required this.warnings,
    required this.selectedBooks,
    required this.selectedFamilies,
    required this.replacedBooks,
    required this.localRevision,
    required this.backupDigest,
  });
  final RestoreCatalog catalog;
  final List<RestoreDecision> decisions;
  final List<String> blockers, warnings;
  final int selectedBooks, selectedFamilies, replacedBooks;
  final String localRevision, backupDigest;
  bool get canPrepare => selectedFamilies > 0 && blockers.isEmpty;
}

/// Every change is made to a new offline snapshot. The active library is only
/// read, except for acquiring its SQLite writer lock during final activation.
class SelectiveRestore {
  SelectiveRestore(this.store, this.root, this.container);
  final ReaderStore store;
  final Directory root, container;
  final _prepared = <String, ({String digest, String review})>{};

  Future<File> _snapshot(Directory work) async {
    final file = File(p.join(work.path, 'local.sqlite'));
    await store.customStatement('VACUUM INTO ?', [file.path]);
    return file;
  }

  Future<T> _operation<T>(
    Future<T> Function(Directory, String) action,
    bool Function()? cancelled,
  ) async {
    if (cancelled?.call() == true) throw const FormatException('选择性恢复已取消');
    // A route can enqueue its last draft synchronously during disposal, before
    // SQLite receives the write. Include it in the local snapshot, and avoid
    // holding the file lease while waiting for an earlier queued operation.
    await DraftIoQueue.drain(store);
    if (cancelled?.call() == true) throw const FormatException('选择性恢复已取消');
    final LibraryFileLease files;
    try {
      files = await lockLibraryFiles(root, cancelled: cancelled);
    } on StateError {
      if (cancelled?.call() == true) {
        throw const FormatException('选择性恢复已取消');
      }
      rethrow;
    }
    try {
      return await _withProtectedFiles(action, cancelled);
    } finally {
      files.close();
    }
  }

  Future<T> _withProtectedFiles<T>(
    Future<T> Function(Directory, String) action,
    bool Function()? cancelled,
  ) async {
    if (cancelled?.call() == true) throw const FormatException('选择性恢复已取消');
    final parent = Directory(p.join(root.path, '.maintenance'));
    verifyRestorePath(parent.path);
    await parent.create(recursive: true);
    final work = await parent.createTemp('selective-');
    final cancel = p.join(work.path, 'cancel');
    final timer = Timer.periodic(const Duration(milliseconds: 50), (_) {
      if (cancelled?.call() == true) File(cancel).writeAsStringSync('cancel');
    });
    try {
      final result = await action(work, cancel);
      return result;
    } finally {
      timer.cancel();
      if (await work.exists()) await work.delete(recursive: true);
    }
  }

  Future<void> _upgrade(BackupPreview backup) async {
    verifyRestorePath(backup.directory);
    verifyRestorePath(p.join(backup.directory, 'reader.sqlite'));
    final parent = p.join(container.path, 'restored-libraries');
    if (!p.equals(p.dirname(backup.directory), parent) ||
        !RegExp(r'^restore-[A-Za-z0-9_-]{1,64}$')
            .hasMatch(p.basename(backup.directory)) ||
        !await File(p.join(backup.directory, 'validated.json')).exists() ||
        p.equals(root.path, backup.directory)) {
      throw const FormatException('请先验证备份，不能合并当前书库自身');
    }
    // Trusted migrations run only on this isolated, already inspected archive.
    final incoming = ReaderStore(
      File(p.join(backup.directory, 'reader.sqlite')),
    );
    try {
      await incoming.customSelect('SELECT count(*) FROM books').get();
    } finally {
      await incoming.close();
    }
  }

  Future<RestoreCatalog> catalog(
    BackupPreview backup, {
    bool Function()? cancelled,
  }) async {
    await _upgrade(backup);
    return _operation((work, cancel) async {
      final snapshot = (await _snapshot(work)).path;
      final incoming = backup.directory;
      return _catalogWorker(snapshot, incoming, cancel);
    }, cancelled);
  }

  Future<RestoreReview> review(
    BackupPreview backup,
    List<RestoreDecision> choices, {
    bool Function()? cancelled,
  }) async {
    await _upgrade(backup);
    return _operation((work, cancel) async {
      final snapshot = (await _snapshot(work)).path;
      final incoming = backup.directory, local = root.path;
      final decisions = List<RestoreDecision>.of(choices);
      return _reviewWorker(snapshot, incoming, local, decisions, cancel);
    }, cancelled);
  }

  Future<BackupPreview> prepare(
    BackupPreview backup,
    RestoreReview reviewed, {
    bool Function()? cancelled,
  }) async {
    if (!reviewed.canPrepare) throw const FormatException('请先处理恢复依赖并确认选择');
    return _operation((work, cancel) async {
      final snapshot = (await _snapshot(work)).path;
      final incoming = backup.directory,
          local = root.path,
          outer = container.path;
      final result = await _prepareWorker(
        snapshot,
        incoming,
        local,
        outer,
        reviewed,
        cancel,
      );
      if (cancelled?.call() == true) {
        await discardPrepared(result);
        throw const FormatException('选择性恢复已取消');
      }
      final directory = result.directory;
      try {
        final digest = await _digestWorker(directory, cancel);
        if (cancelled?.call() == true) throw const FormatException('选择性恢复已取消');
        _prepared[directory] = (digest: digest, review: _reviewSeal(reviewed));
        return result;
      } catch (_) {
        await discardPrepared(result);
        rethrow;
      }
    }, cancelled);
  }

  Future<bool> discardPrepared(BackupPreview preview) =>
      LibraryBackup(store, root, container).discardPrepared(preview);

  Future<void> activate(BackupPreview merged, RestoreReview reviewed) async {
    final prepared = _prepared[merged.directory];
    if (prepared == null || prepared.review != _reviewSeal(reviewed)) {
      throw const FormatException('恢复结果未经过本次确认，请重新预览');
    }
    final directory = merged.directory;
    if (prepared.digest != await _digestWorker(directory)) {
      throw const FormatException('恢复结果已变化，请重新预览');
    }
    // A disposed route's final draft may still be queued outside SQLite. Let
    // it commit before comparing revisions, so a stale merge cannot activate
    // while that last personal edit is written only into the old library.
    await DraftIoQueue.drain(store);
    // A no-row UPDATE obtains SQLite's writer lock. No other connection can
    // commit between this final revision check and publishing the marker.
    var published = false;
    try {
      await store.transaction(() async {
        await store.customStatement('UPDATE books SET title=title WHERE 0');
        final database = p.join(root.path, 'reader.sqlite'), local = root.path;
        final revision = await _revisionWorker(database, local);
        if (revision != reviewed.localRevision) {
          throw const FormatException('当前书库已变化，请重新预览恢复');
        }
        await LibraryBackup(
          store,
          root,
          container,
        ).activate(merged, expectedActiveLibrary: root.path);
        // This transaction only reserves the old library's writer lock. A lost
        // COMMIT acknowledgement cannot undo the already published marker.
        published = true;
      });
    } catch (error, stack) {
      if (!published) rethrow;
      try {
        developer.log(
          'Restore publication succeeded; old-library lock cleanup failed.',
          name: 'bandu.restore',
          error: error,
          stackTrace: stack,
        );
      } catch (_) {
        // Diagnostic reporting cannot undo publication or retain stale state.
      }
    }
    _prepared.remove(directory);
  }
}

Future<RestoreCatalog> _catalogWorker(
  String snapshot,
  String incoming,
  String cancel,
) => Isolate.run(() => _catalog(snapshot, incoming, cancel));
Future<RestoreReview> _reviewWorker(
  String snapshot,
  String incoming,
  String local,
  List<RestoreDecision> choices,
  String cancel,
) => Isolate.run(() => _review(snapshot, incoming, local, choices, cancel));
Future<BackupPreview> _prepareWorker(
  String snapshot,
  String incoming,
  String local,
  String container,
  RestoreReview review,
  String cancel,
) => Isolate.run(
  () => _prepare(snapshot, incoming, local, container, review, cancel),
);
Future<String> _digestWorker(String directory, [String cancel = '']) =>
    Isolate.run(() => _directoryDigest(directory, cancel));
Future<String> _revisionWorker(String database, String local) =>
    Isolate.run(() {
      final db = _open(database, readOnly: true);
      try {
        return _revision(db, local, '');
      } finally {
        db.close();
      }
    });

void _check(String cancel) {
  if (cancel.isNotEmpty && File(cancel).existsSync()) {
    throw const FormatException('选择性恢复已取消');
  }
}

String _q(String name) => '"${name.replaceAll('"', '""')}"';
Database _open(String path, {bool readOnly = false}) {
  verifyRestorePath(path);
  final db = sqlite3.open(
    path,
    mode: readOnly ? OpenMode.readOnly : OpenMode.readWrite,
  );
  db.execute('PRAGMA busy_timeout=5000');
  db.execute('PRAGMA cache_size=-8192');
  db.execute('PRAGMA temp_store=FILE');
  db.execute('PRAGMA trusted_schema=OFF');
  return db;
}

/// Keyset pages include at most 16 rows (one for BLOB tables). Source payloads
/// never accumulate in the dependency graph or the identity maps.
Iterable<Map<String, Object?>> _rows(
  Database db,
  String table,
  String cancel,
) sync* {
  final sql =
      db.select('SELECT sql FROM sqlite_master WHERE name=?', [
            table,
          ]).single['sql']
          as String;
  final without = sql.toUpperCase().contains('WITHOUT ROWID');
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
    final where = after == null
        ? ''
        : ' WHERE ($names)>(${List.filled(keys.length, '?').join(',')})';
    final result = db.select(
      'SELECT ${without ? '' : 'rowid AS __restore_rowid__,'}* FROM ${_q(table)}$where ORDER BY $names LIMIT 1',
      after ?? [],
    );
    if (result.isEmpty) break;
    final row = Map<String, Object?>.from(result.single);
    after = without
        ? [for (final key in keys) row[key]]
        : [row.remove('__restore_rowid__')];
    yield row;
  }
}

class _HashSink implements Sink<Digest> {
  Digest? value;
  @override
  void add(Digest data) {
    value = data;
  }

  @override
  void close() {}
}

/// A content revision independent of VACUUM page layouts, WAL checkpoints and
/// database connection counters. Every persisted value participates.
String _databaseDigest(Database db, String cancel) {
  final out = _HashSink();
  final hash = sha256.startChunkedConversion(out);
  void text(String value) {
    hash.add(utf8.encode('${value.length}:'));
    for (var i = 0; i < value.length; i += 2048) {
      _check(cancel);
      final end = (i + 2048).clamp(0, value.length);
      final bytes = ByteData((end - i) * 2);
      for (var j = i; j < end; j++) {
        bytes.setUint16((j - i) * 2, value.codeUnitAt(j), Endian.little);
      }
      hash.add(bytes.buffer.asUint8List());
    }
  }

  text('${db.select('PRAGMA user_version').single.values.single}');
  for (final schema in db.select(
    "SELECT type,name,sql FROM sqlite_master WHERE name NOT LIKE 'sqlite_%' ORDER BY type,name",
  )) {
    _check(cancel);
    final name = schema['name'] as String;
    text(name);
    text('${schema['sql']}');
    if (schema['type'] != 'table') continue;
    // FTS content is derived and has no role in restore references. Its real
    // shadow tables still participate, avoiding unsupported virtual rowids.
    if ((schema['sql'] as String).toUpperCase().contains('VIRTUAL TABLE')) {
      continue;
    }
    for (final row in _rows(db, name, cancel)) {
      hash.add([255]);
      for (final entry in row.entries) {
        text(entry.key);
        final value = entry.value;
        if (value is Uint8List) {
          text('blob:${value.length}');
          for (var i = 0; i < value.length; i += 8192) {
            hash.add(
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
  hash.close();
  return '${out.value}';
}

String _fileDigest(File file, [String cancel = '']) {
  verifyRestorePath(file.path);
  final out = _HashSink(), reader = file.openSync();
  final sink = sha256.startChunkedConversion(out);
  try {
    while (true) {
      _check(cancel);
      final data = reader.readSync(65536);
      if (data.isEmpty) break;
      sink.add(data);
    }
  } finally {
    reader.closeSync();
    sink.close();
  }
  return '${out.value}';
}

String _revision(Database db, String root, String cancel) =>
    '${_databaseDigest(db, cancel)}:${_managedFilesDigest(root, cancel)}';

String _managedFilesDigest(String root, String cancel) {
  final files = <List<String>>[];
  for (final name in ['originals', 'covers', 'secrets']) {
    final directory = Directory(p.join(root, name));
    verifyRestorePath(directory.path);
    if (!directory.existsSync()) continue;
    for (final entity in directory.listSync(followLinks: false)) {
      _check(cancel);
      if (entity is! File ||
          FileSystemEntity.typeSync(entity.path, followLinks: false) !=
              FileSystemEntityType.file) {
        throw const FormatException('恢复目录包含非普通文件');
      }
      files.add([
        p.relative(entity.path, from: root),
        _fileDigest(entity, cancel),
      ]);
    }
  }
  files.sort((a, b) => a[0].compareTo(b[0]));
  return '${sha256.convert(utf8.encode(jsonEncode(files)))}';
}

String _directoryDigest(String root, String cancel) {
  final db = _open(p.join(root, 'reader.sqlite'), readOnly: true);
  try {
    final marker = File(p.join(root, 'validated.json'));
    return '${sha256.convert(utf8.encode(jsonEncode([_databaseDigest(db, cancel), _managedFilesDigest(root, cancel), marker.existsSync() ? _fileDigest(marker, cancel) : ''])))}';
  } finally {
    db.close();
  }
}

List<RestoreFamily> _families(Database db) => [
  for (final row in db.select(
    '''SELECT f.id,f.current_book_id,b.title,
    (SELECT count(*) FROM book_versions v WHERE v.family_id=f.id) versions,
    EXISTS(SELECT 1 FROM removed_sources r JOIN book_versions v ON v.book_id=r.book_id WHERE v.family_id=f.id) removed
    FROM book_families f JOIN books b ON b.id=f.current_book_id ORDER BY f.id''',
  ))
    RestoreFamily(
      id: row['id'] as int,
      currentBookId: row['current_book_id'] as int,
      sourceVersions: row['versions'] as int,
      title: row['title'] as String,
      removed: row['removed'] == 1,
    ),
];

RestoreCatalog _catalog(String snapshot, String incoming, String cancel) {
  final local = _open(snapshot, readOnly: true),
      backup = _open(p.join(incoming, 'reader.sqlite'), readOnly: true);
  try {
    return RestoreCatalog(
      incoming: _families(backup),
      local: _families(local),
      backupDigest: _directoryDigest(incoming, cancel),
    );
  } finally {
    local.close();
    backup.close();
  }
}

String _reviewSeal(RestoreReview review) =>
    '${sha256.convert(utf8.encode(jsonEncode([
      review.localRevision,
      review.backupDigest,
      [
        for (final d in review.decisions) [d.familyId, d.action.name, d.targetFamilyId],
      ],
      review.selectedBooks,
      review.selectedFamilies,
      review.replacedBooks,
      review.blockers,
      review.warnings,
    ])))}';

const _globals = {
  'api_profiles',
  'local_fonts',
  'shelf_groups',
  'companion_templates',
  'rule_templates',
};

String _restoreKindLabel(String domain) =>
    const <String, String>{
      'ideas': '点子',
      'idea_runs': '点子讨论或总结',
      'idea_revisions': '点子修改版本',
      'idea_drafts': '点子草稿',
      'idea_summary_edits': '手动整理稿',
      'ai_explanations': '伴读解释',
      'ai_drafts': '伴读追问草稿',
      'analysis_jobs': '章节解析',
      'analysis_segments': '解析片段',
      'analysis_outputs': '解析结果',
      'analysis_facts': '解析资料',
      'reports': '拆书报告',
      'report_nodes': '报告分节',
      'report_versions': '报告版本',
      'report_inputs': '报告资料',
      'report_edges': '报告分节关系',
      'quotes': '摘录',
      'reading_marks': '书签或划线',
      'reading_visits': '阅读历史',
      'books': '原文来源',
      'book_versions': '来源版本',
      'book_families': '书籍',
      'removed_generated': '内容清理记录',
      'removed_sources': '旧来源清理记录',
    }[domain] ??
    '关联记录';

List<String> _tables(Database db) {
  final result = <String>[];
  for (final row in db.select(
    "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%' ORDER BY name",
  )) {
    final name = row['name'] as String;
    if (RestoreRowCodec.excludedTables.contains(name)) continue;
    if (!RestoreRowCodec.supportedTables.contains(name)) {
      throw FormatException('尚不支持合并的数据表：$name');
    }
    result.add(name);
  }
  return result;
}

class _Selection {
  final ids = <String, Set<Object>>{};
  final retainedUsage = <Object>{};
  Set<Object> domain(String name) => ids.putIfAbsent(name, () => {});
  bool includes(String name, Object? value) =>
      value != null && ids[name]?.contains(value) == true;
  bool row(String table, Map<String, Object?> row) {
    if (table == 'ai_usage_attempts') {
      return !retainedUsage.contains(row['id']) &&
          (includes('ai_usage_attempts', row['id']) ||
              includes('books', row['book_id']));
    }
    final owner = RestoreRowCodec.ownershipReferences(table, row);
    if (owner.isNotEmpty) {
      return owner.any((r) => includes(r.domain, r.identity));
    }
    final pk = RestoreRowCodec.primaryIdentityColumns[table];
    return _globals.contains(table) &&
        pk?.length == 1 &&
        includes(table, row[pk!.single]);
  }
}

Set<int> _familyBooks(Database db, Set<int> families) => {
  for (final family in families)
    for (final row in db.select(
      'SELECT book_id FROM book_versions WHERE family_id=?',
      [family],
    ))
      row['book_id'] as int,
};

_Selection _closure(
  Database db,
  Set<int> families,
  String cancel, {
  bool globals = true,
}) {
  final selection = _Selection();
  selection.domain('books').addAll(_familyBooks(db, families));
  selection.domain('book_families').addAll(families);
  final tables = _tables(db);
  bool changed;
  do {
    changed = false;
    for (final table in tables) {
      for (final row in _rows(db, table, cancel)) {
        if (!selection.row(table, row)) continue;
        // Incoming aliases need their canonical evidence. A local removal
        // closure owns only the selected books' records: following this edge
        // there would delete another, unselected book's canonical history.
        if (globals &&
            table == 'restored_usage_links' &&
            selection.domain('ai_usage_attempts').add(row['attempt_id']!)) {
          changed = true;
        }
        for (final key
            in RestoreRowCodec.primaryIdentityColumns[table] ??
                const <String>[]) {
          final id = row[key];
          if (id != null && selection.domain(table).add(id)) changed = true;
        }
        if (globals) {
          for (final ref in RestoreRowCodec.references(
            table,
            _effectiveUsageRow(table, row, selection),
          )) {
            if (_globals.contains(ref.domain) &&
                selection.domain(ref.domain).add(ref.identity)) {
              changed = true;
            }
          }
        }
      }
    }
  } while (changed);
  return selection;
}

Map<String, Object?> _effectiveUsageRow(
  String table,
  Map<String, Object?> row,
  _Selection selection,
) {
  if (table != 'ai_usage_attempts' ||
      selection.includes('books', row['book_id'])) {
    return row;
  }
  return {...row, 'book_id': null, 'analysis_job_id': null, 'report_id': null};
}

String _archiveSha(String incoming) {
  final marker = jsonDecode(
    File(p.join(incoming, 'validated.json')).readAsStringSync(),
  );
  final digest = marker is Map ? marker['archiveSha256'] : null;
  if (digest is! String || !RegExp(r'^[0-9a-f]{64}$').hasMatch(digest)) {
    throw const FormatException('备份缺少经验证的原归档指纹，请重新选择备份');
  }
  return digest;
}

Map<int, int> _existingUsage(
  Database local,
  Database incoming,
  _Selection selected,
  String archive,
  String cancel,
) {
  final ledger = RestoreUsageLedger(local), matches = <int, int>{};
  for (final row in _rows(incoming, 'ai_usage_attempts', cancel)) {
    if (!selected.row('ai_usage_attempts', row)) continue;
    final existing = ledger.existingAttempt(archive, row, incoming: incoming);
    if (existing != null) matches[row['id'] as int] = existing;
  }
  return matches;
}

void _preserveSharedUsage(
  Database db,
  _Selection removal,
  Set<int> incomingReuse,
  String cancel,
) {
  for (final row in _rows(db, 'ai_usage_attempts', cancel)) {
    if (!removal.row('ai_usage_attempts', row)) continue;
    final id = row['id'] as int;
    final shared = db
        .select('SELECT book_id FROM restored_usage_links WHERE attempt_id=?', [
          id,
        ])
        .any((link) => !removal.includes('books', link['book_id']));
    if (incomingReuse.contains(id) || shared) {
      removal.retainedUsage.add(id);
      removal.domain('ai_usage_attempts').remove(id);
    }
  }
}

bool _identityExists(Database db, RestoreReference ref) {
  final pk = RestoreRowCodec.primaryIdentityColumns[ref.domain];
  if (pk?.length != 1) return false;
  return db.select(
    'SELECT 1 FROM ${_q(ref.domain)} WHERE ${_q(pk!.single)}=? LIMIT 1',
    [ref.identity],
  ).isNotEmpty;
}

RestoreReview _review(
  String snapshot,
  String incoming,
  String localRoot,
  List<RestoreDecision> decisions,
  String cancel,
) {
  _check(cancel);
  final local = _open(snapshot, readOnly: true),
      backup = _open(p.join(incoming, 'reader.sqlite'), readOnly: true);
  try {
    final catalog = RestoreCatalog(
      incoming: _families(backup),
      local: _families(local),
      backupDigest: _directoryDigest(incoming, cancel),
    );
    final issues = <String>{}, warnings = <String>{};
    final selected = <int>{}, replaced = <int>{}, seen = <int>{};
    final incomingFamilies = {for (final f in catalog.incoming) f.id: f};
    final localFamilies = {for (final f in catalog.local) f.id: f};
    for (final decision in decisions) {
      if (!seen.add(decision.familyId)) {
        throw const FormatException('同一本书存在重复恢复选择');
      }
      if (!incomingFamilies.containsKey(decision.familyId)) {
        throw const FormatException('选择的备份书籍已不存在');
      }
      if (decision.action == RestoreAction.skip) continue;
      selected.add(decision.familyId);
      if (decision.action == RestoreAction.replace) {
        final target = decision.targetFamilyId;
        if (target == null || !localFamilies.containsKey(target)) {
          issues.add(
            '请为「${incomingFamilies[decision.familyId]!.title}」明确选择本机替换目标',
          );
        } else if (!replaced.add(target)) {
          issues.add('不能把多本备份书籍替换到同一本本机书籍');
        }
      } else if (decision.targetFamilyId != null) {
        throw const FormatException('另存副本不能指定替换目标');
      }
    }
    if (selected.isEmpty) issues.add('尚未选择需要恢复的书籍');
    final selection = _closure(backup, selected, cancel);
    final reusedUsage = <int>{};
    try {
      reusedUsage.addAll(
        _existingUsage(
          local,
          backup,
          selection,
          _archiveSha(incoming),
          cancel,
        ).values,
      );
    } on FormatException catch (error) {
      issues.add('历史用量身份冲突：${error.message}');
    }
    for (final table in _tables(backup)) {
      for (final row in _rows(backup, table, cancel)) {
        if (!selection.row(table, row)) continue;
        for (final ref in RestoreRowCodec.references(
          table,
          _effectiveUsageRow(table, row, selection),
        )) {
          if (selection.includes(ref.domain, ref.identity) ||
              _globals.contains(ref.domain)) {
            continue;
          }
          if (_identityExists(backup, ref)) {
            String target = '${_restoreKindLabel(ref.domain)} #${ref.identity}';
            if (ref.domain == 'books') {
              final b = backup.select('SELECT title FROM books WHERE id=?', [
                ref.identity,
              ]);
              target = '书籍「${b.single['title']}」（原文 #${ref.identity}）';
            }
            if (issues.length < 256) {
              issues.add('所选内容依赖未选择的 $target；请选择其完整书籍或跳过当前书籍');
            }
          }
        }
      }
    }
    final removal = _closure(local, replaced, cancel, globals: false);
    _preserveSharedUsage(local, removal, reusedUsage, cancel);
    for (final table in _tables(local)) {
      for (final row in _rows(local, table, cancel)) {
        if (removal.row(table, row)) continue;
        final effective =
            table == 'ai_usage_attempts' &&
                removal.retainedUsage.contains(row['id'])
            ? {
                ...row,
                'book_id': null,
                'analysis_job_id': null,
                'report_id': null,
              }
            : row;
        for (final ref in RestoreRowCodec.references(table, effective)) {
          if (removal.includes(ref.domain, ref.identity) &&
              issues.length < 256) {
            issues.add(
              '本机未替换的${_restoreKindLabel(table)}仍引用目标${_restoreKindLabel(ref.domain)} #${ref.identity}，不能替换；请改用另存副本',
            );
          }
        }
      }
    }
    if (replaced.isNotEmpty) {
      warnings.add('替换会在新书库中删除目标书籍的全部来源版本及其本机点子、草稿、历史与阅读记录，改用备份内容；原书库仍保留。');
    }
    warnings.add('按完整来源版本链恢复；未选择的跨书依赖不会自动导入。');
    warnings.add('导入的接口使用新编号，不关联本机密钥；当前书库已有接口和密钥保留。AI 任务保持暂停，不会自动请求。');
    warnings.add('检索索引会在使用时分批重建，不恢复文件删除队列。');
    warnings.add('同一历史请求在全局用量中只计一次；复制书籍保留各自的历史归属，不产生新的请求记录。');
    return RestoreReview(
      catalog: catalog,
      decisions: List.unmodifiable(decisions),
      blockers: List.unmodifiable(issues),
      warnings: List.unmodifiable(warnings),
      selectedBooks: selection.domain('books').length,
      selectedFamilies: selected.length,
      replacedBooks: removal.domain('books').length,
      localRevision: _revision(local, localRoot, cancel),
      backupDigest: catalog.backupDigest,
    );
  } finally {
    local.close();
    backup.close();
  }
}

List<String> _primaryKeys(Database db, String table) {
  final columns =
      db
          .select('PRAGMA table_info(${_q(table)})')
          .where((r) => (r['pk'] as int) > 0)
          .toList()
        ..sort((a, b) => (a['pk'] as int).compareTo(b['pk'] as int));
  if (columns.isEmpty) throw FormatException('缺少合并主键：$table');
  return columns.map((r) => r['name'] as String).toList();
}

void _deleteSelected(Database db, _Selection selection, String cancel) {
  for (final table in _tables(db)) {
    final keys = _primaryKeys(db, table);
    // Materialize keys only; a DELETE may otherwise move the scan's cursor.
    final batch = <List<Object?>>[];
    for (final row in _rows(db, table, cancel)) {
      if (!selection.row(table, row)) continue;
      batch.add([for (final key in keys) row[key]]);
      if (batch.length >= 64) {
        for (final values in batch) {
          db.execute(
            'DELETE FROM ${_q(table)} WHERE ${keys.map((k) => '${_q(k)} IS ?').join(' AND ')}',
            values,
          );
        }
        batch.clear();
      }
    }
    for (final values in batch) {
      db.execute(
        'DELETE FROM ${_q(table)} WHERE ${keys.map((k) => '${_q(k)} IS ?').join(' AND ')}',
        values,
      );
    }
  }
}

void _clearDerived(Database db) {
  for (final table in [
    'recall_chunks',
    'recall_state',
    'analysis_search',
    'analysis_search_state',
    'file_cleanup',
  ]) {
    db.execute('DELETE FROM ${_q(table)}');
  }
  for (final name in ['recall_fts', 'analysis_fts']) {
    db.execute('INSERT INTO ${_q(name)}(${_q(name)}) VALUES(?)', [
      'delete-all',
    ]);
  }
}

Map<String, Map<Object, Object>> _allocate(
  Database local,
  Database incoming,
  _Selection selection,
  String nonce,
  String archive,
  String cancel,
) {
  final wanted = <String, Set<Object>>{
    for (final entry in selection.ids.entries) entry.key: Set.of(entry.value),
  };
  void add(String domain, Object value) {
    wanted.putIfAbsent(domain, () => {}).add(value);
  }

  for (final table in _tables(incoming)) {
    for (final row in _rows(incoming, table, cancel)) {
      if (!selection.row(table, row)) continue;
      for (final ref in RestoreRowCodec.references(
        table,
        _effectiveUsageRow(table, row, selection),
      )) {
        add(ref.domain, ref.identity);
      }
      for (final entry
          in (RestoreRowCodec.additionalIdentityColumns[table] ??
                  const <String, String>{})
              .entries) {
        final value = row[entry.key];
        if (value != null && value != '') add(entry.value, value);
      }
    }
  }
  final result = <String, Map<Object, Object>>{};
  var textId = 0;
  for (final entry in wanted.entries) {
    if (const {
      'ai_usage_attempts',
      'restored_usage_links',
      'usage_calls',
    }.contains(entry.key)) {
      continue;
    }
    final mapping = <Object, Object>{};
    result[entry.key] = mapping;
    final pk = RestoreRowCodec.primaryIdentityColumns[entry.key];
    var next = pk?.length == 1
        ? (local
              .select(
                'SELECT coalesce(max(${_q(pk!.single)}),0) n FROM ${_q(entry.key)}',
              )
              .single['n'])
        : 0;
    if (next is! int) next = 0;
    final values = entry.value.toList()
      ..sort(
        (a, b) => a is int && b is int ? a.compareTo(b) : '$a'.compareTo('$b'),
      );
    for (final value in values) {
      if (value is int) {
        if (next >= 0x7ffffffffffffffe) {
          throw const FormatException('身份编号超出支持范围');
        }
        mapping[value] = ++next;
      } else if (value is String) {
        if (entry.key == 'local_fonts' || entry.key == 'shelf_groups') {
          mapping[value] = value;
        } else {
          mapping[value] = 'restore_${nonce}_${++textId}';
        }
      } else {
        throw const FormatException('身份编号类型不受支持');
      }
    }
  }
  final ledger = RestoreUsageLedger(local);
  final existing = _existingUsage(local, incoming, selection, archive, cancel);
  final positionsWanted = <int>{};
  for (final row in _rows(incoming, 'ai_usage_attempts', cancel)) {
    if (selection.row('ai_usage_attempts', row)) {
      positionsWanted.add(row['id'] as int);
    }
  }
  for (final row in _rows(incoming, 'restored_usage_links', cancel)) {
    if (selection.row('restored_usage_links', row)) {
      positionsWanted.add(row['id'] as int);
    }
  }
  final positions = <Object, Object>{};
  var nextPosition = ledger.maxPosition;
  final ordered = positionsWanted.toList()..sort();
  for (final old in ordered) {
    if (nextPosition >= 0x7ffffffffffffffe) {
      throw const FormatException('用量历史位置超出支持范围');
    }
    positions[old] = ++nextPosition;
  }
  result['usage_positions'] = positions;
  result['restored_usage_links'] = positions;
  final canonical = <Object, Object>{}, calls = <Object, Object>{};
  result['ai_usage_attempts'] = canonical;
  result['usage_calls'] = calls;
  for (final row in _rows(incoming, 'ai_usage_attempts', cancel)) {
    if (!selection.row('ai_usage_attempts', row)) continue;
    final old = row['id'] as int, reused = existing[old];
    canonical[old] = reused ?? positions[old]!;
    if (reused != null) {
      final call = local.select(
        'SELECT call_id FROM ai_usage_attempts WHERE id=?',
        [reused],
      ).single['call_id']!;
      final previous = calls[row['call_id']];
      if (previous != null && previous != call) {
        throw const FormatException('历史请求的尝试分组不一致');
      }
      calls[row['call_id']!] = call;
    }
  }
  for (final row in _rows(incoming, 'ai_usage_attempts', cancel)) {
    if (selection.row('ai_usage_attempts', row)) {
      calls.putIfAbsent(
        row['call_id']!,
        () => ledger.canonicalCallId(archive, row['call_id'] as String),
      );
    }
  }
  final usage = positions;
  final cursors = <Object, Object>{};
  result['usage_cursors'] = cursors;
  for (final row in _rows(incoming, 'reports', cancel)) {
    if (!selection.row('reports', row)) continue;
    final old = row['after_usage'] as int;
    if (old == 0) continue;
    var mapped = 0;
    for (final entry in usage.entries) {
      if (entry.key is int &&
          (entry.key as int) <= old &&
          (entry.value as int) > mapped) {
        mapped = entry.value as int;
      }
    }
    cursors[old] = mapped;
  }
  return result;
}

void _ordinaryManaged(String path, String parent) {
  verifyRestorePath(path);
  final file = p.normalize(p.absolute(path)),
      directory = p.normalize(p.absolute(parent));
  if (!p.equals(p.dirname(file), directory) ||
      FileSystemEntity.typeSync(file, followLinks: false) !=
          FileSystemEntityType.file ||
      FileSystemEntity.typeSync(directory, followLinks: false) !=
          FileSystemEntityType.directory) {
    throw const FormatException('受管理的来源文件缺失或包含链接，当前书库保留');
  }
}

void _copy(
  String source,
  String target,
  String cancel, {
  String? digest,
  int? bytes,
}) {
  _check(cancel);
  verifyRestorePath(source);
  verifyRestorePath(target);
  File(target).parent.createSync(recursive: true);
  if (FileSystemEntity.typeSync(target, followLinks: false) !=
      FileSystemEntityType.notFound) {
    throw const FormatException('恢复文件目标发生冲突');
  }
  final input = File(source).openSync(),
      output = File(target).openSync(mode: FileMode.writeOnly);
  final result = _HashSink();
  final hash = sha256.startChunkedConversion(result);
  var length = 0;
  try {
    while (true) {
      _check(cancel);
      final chunk = input.readSync(65536);
      if (chunk.isEmpty) break;
      output.writeFromSync(chunk);
      hash.add(chunk);
      length += chunk.length;
    }
    output.flushSync();
  } finally {
    input.closeSync();
    output.closeSync();
    hash.close();
  }
  if ((digest != null && '${result.value}' != digest) ||
      (bytes != null && length != bytes)) {
    throw const FormatException('来源文件已变化，请重新预览');
  }
}

Map<String, String> _copySources(
  Database db,
  String sourceRoot,
  String targetRoot,
  String cancel, {
  Map<Object, Object>? bookIds,
  _Selection? selection,
}) {
  final paths = <String, String>{};
  for (final row in _rows(db, 'books', cancel)) {
    if (selection != null && !selection.row('books', row)) continue;
    final id = row['id'] as int,
        newId = (bookIds?[id] ?? id) as int,
        original = row['path'] as String;
    final target = p.join(
      targetRoot,
      'originals',
      '$newId${p.extension(original).toLowerCase()}',
    );
    paths[original] = target;
    if (db.select('SELECT 1 FROM removed_sources WHERE book_id=?', [
      id,
    ]).isNotEmpty) {
      if (FileSystemEntity.typeSync(target, followLinks: false) !=
          FileSystemEntityType.notFound) {
        throw const FormatException('已移除来源不应恢复原文件');
      }
      continue;
    }
    _ordinaryManaged(original, p.join(sourceRoot, 'originals'));
    final fingerprint = db.select(
      'SELECT bytes,sha256 FROM original_fingerprints WHERE book_id=?',
      [id],
    );
    _copy(
      original,
      target,
      cancel,
      digest: fingerprint.isEmpty
          ? _fileDigest(File(original), cancel)
          : fingerprint.single['sha256'] as String,
      bytes: fingerprint.isEmpty
          ? File(original).lengthSync()
          : fingerprint.single['bytes'] as int,
    );
  }
  for (final row in _rows(db, 'book_library', cancel)) {
    if (selection != null && !selection.row('book_library', row)) continue;
    final cover = row['cover'] as String;
    if (cover.isEmpty || paths.containsKey(cover)) continue;
    if (!RegExp(r'^[1-9][0-9]*-[0-9]+\.png$').hasMatch(cover)) {
      throw const FormatException('封面路径无效');
    }
    final newId = (bookIds?[row['book_id']] ?? row['book_id']) as int;
    final name = bookIds == null ? cover : '$newId-${cover.split('-').last}';
    final source = p.join(sourceRoot, 'covers', cover),
        target = p.join(targetRoot, 'covers', name);
    _ordinaryManaged(source, p.join(sourceRoot, 'covers'));
    _copy(source, target, cancel, digest: _fileDigest(File(source), cancel));
    paths[cover] = name;
  }
  return paths;
}

void _mergeUsage(
  Database db,
  Database incoming,
  _Selection selected,
  RestoreIdentityMaps maps,
  String archive,
  String cancel,
) {
  final ledger = RestoreUsageLedger(db);
  for (final row in _rows(incoming, 'ai_usage_attempts', cancel)) {
    if (!selected.row('ai_usage_attempts', row)) continue;
    final canonical = maps.resolve('ai_usage_attempts', row['id']!) as int;
    ledger.recordOrigin(archive, row, canonical);
    if (!selected.includes('books', row['book_id'])) continue;
    final linked = incoming
        .select(
          '''SELECT 1 FROM restored_usage_links
      WHERE attempt_id=? AND book_id=? LIMIT 1''',
          [row['id'], row['book_id']],
        )
        .isNotEmpty;
    if (linked) continue;
    final mapped = RestoreRowCodec.rewrite('ai_usage_attempts', row, maps);
    ledger.addOwnerLink(
      canonical,
      ownerUsageId: maps.resolve('usage_positions', row['id']!) as int,
      bookId: mapped['book_id'] as int,
      analysisJobId: mapped['analysis_job_id'] as int?,
      reportId: mapped['report_id'] as int?,
    );
  }
  for (final row in _rows(incoming, 'restore_usage_origins', cancel)) {
    if (!selected.row('restore_usage_origins', row)) continue;
    final mapped = RestoreRowCodec.rewrite('restore_usage_origins', row, maps);
    db.execute('INSERT OR IGNORE INTO restore_usage_origins VALUES(?,?,?,?)', [
      mapped['archive_sha256'],
      mapped['source_call_id'],
      mapped['source_attempt'],
      mapped['attempt_id'],
    ]);
    final found = db.select(
      '''SELECT attempt_id FROM restore_usage_origins
      WHERE archive_sha256=? AND source_call_id=? AND source_attempt=?''',
      [
        mapped['archive_sha256'],
        mapped['source_call_id'],
        mapped['source_attempt'],
      ],
    );
    if (found.single['attempt_id'] != mapped['attempt_id']) {
      throw const FormatException('历史用量来源指向不同请求，当前书库保留');
    }
  }
  for (final row in _rows(incoming, 'restored_usage_links', cancel)) {
    if (!selected.row('restored_usage_links', row)) continue;
    final mapped = RestoreRowCodec.rewrite('restored_usage_links', row, maps);
    ledger.addOwnerLink(
      mapped['attempt_id'] as int,
      ownerUsageId: mapped['id'] as int,
      bookId: mapped['book_id'] as int,
      analysisJobId: mapped['analysis_job_id'] as int?,
      reportId: mapped['report_id'] as int?,
    );
  }
  validateRestoreUsage(db);
}

void _pause(Database db) {
  db.execute(
    "UPDATE ai_explanations SET status='paused' WHERE status IN ('running','queued')",
  );
  db.execute(
    "UPDATE idea_runs SET status='paused' WHERE status IN ('running','queued')",
  );
  db.execute(
    "UPDATE analysis_jobs SET status='paused' WHERE status IN ('preparing','waiting','running')",
  );
  db.execute(
    "UPDATE analysis_outputs SET status='paused' WHERE status='running'",
  );
  db.execute(
    "UPDATE analysis_segments SET status='failed' WHERE status='running'",
  );
  db.execute(
    "UPDATE pdf_documents SET status='paused' WHERE status IN ('pending','running')",
  );
  db.execute(
    "UPDATE ai_usage_attempts SET state='interrupted' WHERE state='running'",
  );
}

BackupPreview _prepare(
  String snapshot,
  String incoming,
  String localRoot,
  String container,
  RestoreReview reviewed,
  String cancel,
) {
  final fresh = _review(
    snapshot,
    incoming,
    localRoot,
    reviewed.decisions,
    cancel,
  );
  if (!fresh.canPrepare || _reviewSeal(fresh) != _reviewSeal(reviewed)) {
    throw const FormatException('备份或当前书库已变化，请重新预览恢复');
  }
  final parent = Directory(p.join(container, 'restored-libraries'));
  verifyRestorePath(parent.path);
  parent.createSync(recursive: true);
  final target = parent.createTempSync('restore-');
  var success = false;
  Database? output, backup;
  try {
    _check(cancel);
    File(snapshot).copySync(p.join(target.path, 'reader.sqlite'));
    final db = output = _open(p.join(target.path, 'reader.sqlite'));
    backup = _open(p.join(incoming, 'reader.sqlite'), readOnly: true);
    final families = {
      for (final d in reviewed.decisions)
        if (d.action != RestoreAction.skip) d.familyId,
    };
    final replace = {
      for (final d in reviewed.decisions)
        if (d.action == RestoreAction.replace) d.targetFamilyId!,
    };
    final selected = _closure(backup, families, cancel);
    final removed = _closure(db, replace, cancel, globals: false);
    final maps = _allocate(
      db,
      backup,
      selected,
      p.basename(target.path).substring(8),
      _archiveSha(incoming),
      cancel,
    );
    _preserveSharedUsage(
      db,
      removed,
      (maps['ai_usage_attempts']?.values ?? const <Object>[])
          .cast<int>()
          .toSet(),
      cancel,
    );
    db.execute('PRAGMA foreign_keys=OFF');
    for (final name in contentRemovalTriggerNames) {
      db.execute('DROP TRIGGER IF EXISTS ${_q(name)}');
    }
    db.execute('BEGIN IMMEDIATE');
    _clearDerived(db);
    for (final id in removed.retainedUsage) {
      db.execute(
        'UPDATE ai_usage_attempts SET book_id=NULL,analysis_job_id=NULL,report_id=NULL WHERE id=?',
        [id],
      );
    }
    _deleteSelected(db, removed, cancel);
    final localPaths = _copySources(db, localRoot, target.path, cancel);
    for (final table in RestoreRowCodec.managedPathColumns.keys) {
      final keys = _primaryKeys(db, table);
      for (final row in _rows(db, table, cancel)) {
        for (final column in RestoreRowCodec.managedPathColumns[table]!) {
          final old = row[column];
          if (old == null || old == '') continue;
          final next = localPaths[old];
          if (next == null) throw FormatException('本机受管路径缺少映射：$table.$column');
          db.execute(
            'UPDATE ${_q(table)} SET ${_q(column)}=? WHERE ${keys.map((k) => '${_q(k)} IS ?').join(' AND ')}',
            [next, for (final key in keys) row[key]],
          );
        }
      }
    }
    final paths = _copySources(
      backup,
      incoming,
      target.path,
      cancel,
      bookIds: maps['books'],
      selection: selected,
    );
    final identities = RestoreIdentityMaps(ids: maps, paths: paths);
    for (final table in _tables(backup)) {
      if (table == 'restore_usage_origins' || table == 'restored_usage_links') {
        continue;
      }
      for (final row in _rows(backup, table, cancel)) {
        if (!selected.row(table, row)) continue;
        final mapped = RestoreRowCodec.rewrite(
          table,
          _effectiveUsageRow(table, row, selected),
          identities,
        );
        if (table == 'ai_usage_attempts' &&
            db.select('SELECT 1 FROM ai_usage_attempts WHERE id=?', [
              mapped['id'],
            ]).isNotEmpty) {
          continue;
        }
        if (table == 'local_fonts' || table == 'shelf_groups') {
          final pk = RestoreRowCodec.primaryIdentityColumns[table]!.single;
          if (db.select('SELECT 1 FROM ${_q(table)} WHERE ${_q(pk)}=?', [
            mapped[pk],
          ]).isNotEmpty) {
            continue;
          }
        }
        final columns = mapped.keys.toList();
        db.execute(
          'INSERT INTO ${_q(table)}(${columns.map(_q).join(',')}) VALUES(${List.filled(columns.length, '?').join(',')})',
          [for (final key in columns) mapped[key]],
        );
      }
    }
    _mergeUsage(
      db,
      backup,
      selected,
      identities,
      _archiveSha(incoming),
      cancel,
    );
    _pause(db);
    normalizeReplyDraftIdentitiesInPrivateSnapshot(db);
    validateRestoredLibraryData(db);
    db.execute('COMMIT');
    db.close();
    output = null;
    // Reinstall trusted guards and verify contexts against the final schema.
    // ReaderStore installs guards on the next open; no imported SQL executes.
    final secretDir = Directory(p.join(localRoot, 'secrets'));
    if (secretDir.existsSync()) {
      for (final file in secretDir.listSync(followLinks: false)) {
        if (file is! File ||
            !RegExp(r'^[A-Za-z0-9_-]+\.secret$')
                .hasMatch(p.basename(file.path))) {
          continue;
        }
        _ordinaryManaged(file.path, secretDir.path);
        _copy(
          file.path,
          p.join(target.path, 'secrets', p.basename(file.path)),
          cancel,
          digest: _fileDigest(file, cancel),
        );
      }
    }
    final verified = _open(
      p.join(target.path, 'reader.sqlite'),
      readOnly: true,
    );
    late Map<String, dynamic> metadata;
    try {
      validateRestoredLibraryData(verified);
      metadata = {
        'format': 'bandu-library',
        'version': 1,
        'schema': verified.select('PRAGMA user_version').single.values.single,
        'created': DateTime.now().toUtc().toIso8601String(),
        'books': verified.select('SELECT count(*) n FROM books').single['n'],
        'logicalBooks': _families(verified).length,
        'ideas': verified.select('SELECT count(*) n FROM ideas').single['n'],
        'secrets': false,
        'selectiveRestore': true,
        'incomingCredentialsImported': false,
        'localCredentialsPreserved': true,
        'reviewSeal': _reviewSeal(reviewed),
      };
    } finally {
      verified.close();
    }
    File(p.join(target.path, 'validated.json'))
        .writeAsStringSync(jsonEncode(metadata), flush: true);
    _check(cancel);
    final activationSeal = sealRestoredLibrarySync(
      target.path,
      cancelPath: cancel,
    );
    _check(cancel);
    final preview = BackupPreview(
      target.path,
      metadata,
      File(p.join(target.path, 'reader.sqlite')).lengthSync(),
      activationSeal: activationSeal,
    );
    success = true;
    return preview;
  } finally {
    output?.close();
    backup?.close();
    if (!success && target.existsSync()) target.deleteSync(recursive: true);
  }
}
