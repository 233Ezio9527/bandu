import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart';

import 'content_removal_schema.dart';
import 'reader_store.dart';

typedef CleanupDatabaseRevision = ({
  int totalChanges,
  int dataVersion,
  int schemaVersion,
});

class GeneratedCleanupEntry {
  const GeneratedCleanupEntry({
    required this.kind,
    required this.id,
    required this.bookId,
    required this.created,
    required this.status,
    required this.payloadBytes,
    required this.removed,
  });
  final String kind, created, status;
  final int id, bookId, payloadBytes;
  final bool removed;
  String get key => '$kind:$id';
}

class GeneratedCleanupPage {
  const GeneratedCleanupPage(this.entries, this.hasMore);
  final List<GeneratedCleanupEntry> entries;
  final bool hasMore;
}

/// A connection-bound review snapshot, never a hash of the original body.
class GeneratedCleanupSnapshot {
  const GeneratedCleanupSnapshot._(
    this.entry,
    this.revision,
    this.signature,
    this._owner,
  );
  final GeneratedCleanupEntry entry;
  final CleanupDatabaseRevision revision;
  final String signature;
  final Object _owner;
}

/// Read-only cleanup discovery. octet_length reads column-size metadata;
/// generation bodies never cross the database boundary during preview.
class GeneratedCleanup {
  GeneratedCleanup(this.store);
  final ReaderStore store;
  final _identity = Object();

  GeneratedRemovalShape _shape(String kind, int bookId) {
    final result = generatedRemovalShapes[kind];
    if (result == null || bookId < 1) throw ArgumentError('清理选择无效');
    return result;
  }

  String _columns(GeneratedRemovalShape shape) {
    final size = shape.payload.entries
        .map(
          (field) =>
              "COALESCE(octet_length(g.${field.key}),0)-octet_length('${field.value}')",
        )
        .join('+');
    final derived = shape.table == 'analysis_outputs'
        ? '''+COALESCE((SELECT SUM(octet_length(f.kind)+octet_length(f.name)+octet_length(f.body)+octet_length(f.quote)) FROM analysis_facts f WHERE f.output_id=g.id),0)
          +COALESCE((SELECT octet_length(x.tokens) FROM analysis_search x WHERE x.output_id=g.id),0)'''
        : '';
    return '''g.id,${shape.owner} owner,
      CASE WHEN typeof(g.created)<>'text' OR octet_length(g.created)>100 THEN '' ELSE g.created END created,
      CASE WHEN typeof(g.status)<>'text' OR octet_length(g.status)>100 THEN 'invalid' ELSE g.status END status,
      MAX(0,$size$derived) payload_bytes,CASE WHEN c.row_id IS NULL THEN 0 ELSE 1 END removed''';
  }

  GeneratedCleanupEntry _entry(String kind, QueryRow row) =>
      GeneratedCleanupEntry(
        kind: kind,
        id: row.read<int>('id'),
        bookId: row.read<int>('owner'),
        created: row.read<String>('created'),
        status: row.read<String>('status'),
        payloadBytes: row.read<int>('payload_bytes'),
        removed: row.read<int>('removed') != 0,
      );

  /// These counters are meaningful only on this ReaderStore's single native
  /// connection. total_changes observes local writes, data_version observes
  /// commits by other connections, and schema_version observes DDL changes.
  Future<CleanupDatabaseRevision> revision() async {
    final row = await store.customSelect(
      '''SELECT total_changes() changes,
      d.data_version,s.schema_version FROM pragma_data_version d,pragma_schema_version s''',
    ).getSingle();
    return (
      totalChanges: row.read<int>('changes'),
      dataVersion: row.read<int>('data_version'),
      schemaVersion: row.read<int>('schema_version'),
    );
  }

  Future<void> requireUnchanged(GeneratedCleanupSnapshot snapshot) async {
    if (!identical(snapshot._owner, _identity) ||
        await revision() != snapshot.revision) {
      throw StateError('数据已变化或预览已失效，请重新查看影响后再清理');
    }
  }

  Future<GeneratedCleanupPage> page(
    int bookId,
    String kind, {
    int? beforeId,
    int limit = 20,
  }) async {
    final shape = _shape(kind, bookId);
    if (limit < 1 || limit > 50 || beforeId != null && beforeId < 1) {
      throw ArgumentError('清理列表分页无效');
    }
    final rows = await store
        .customSelect(
          '''SELECT ${_columns(shape)}
      FROM ${shape.from} LEFT JOIN removed_generated c ON c.kind=? AND c.row_id=g.id
      WHERE ${shape.owner}=? ${beforeId == null ? '' : 'AND g.id<?'}
      ORDER BY g.id DESC LIMIT ?''',
          variables: [
            Variable(kind),
            Variable(bookId),
            if (beforeId != null) Variable(beforeId),
            Variable(limit + 1),
          ],
        )
        .get();
    return GeneratedCleanupPage(
      List.unmodifiable(rows.take(limit).map((r) => _entry(kind, r))),
      rows.length > limit,
    );
  }

  Future<GeneratedCleanupSnapshot> inspect(
    int bookId,
    String kind,
    int id, {
    bool Function()? cancelled,
  }) async {
    final shape = _shape(kind, bookId);
    if (id < 1) throw ArgumentError('清理成果身份无效');
    void active() {
      if (cancelled?.call() ?? false) throw StateError('清理预览已取消');
    }

    active();
    Future<GeneratedCleanupSnapshot> read() async {
      final before = await revision();
      final row = await store
          .customSelect(
            '''SELECT ${_columns(shape)}
        FROM ${shape.from} LEFT JOIN removed_generated c ON c.kind=? AND c.row_id=g.id
        WHERE g.id=? AND ${shape.owner}=?''',
            variables: [Variable(kind), Variable(id), Variable(bookId)],
          )
          .getSingleOrNull();
      active();
      if (row == null) throw StateError('所选成果不存在或不属于本书');
      final entry = _entry(kind, row);
      if (entry.removed) throw StateError('所选成果已清理，请刷新列表');
      if (['running', 'queued', 'invalid'].contains(entry.status)) {
        throw StateError('成果正在生成或状态无效，请先完成或停止任务');
      }
      if (await revision() != before) throw StateError('预览期间数据变化，请重试');
      final signature = sha256
          .convert(
            utf8.encode(
              jsonEncode({
                'format': 'bandu-generated-preview-v1',
                'kind': kind,
                'id': id,
                'book': bookId,
                'created': entry.created,
                'status': entry.status,
                'payloadBytes': entry.payloadBytes,
                'changes': before.totalChanges,
                'dataVersion': before.dataVersion,
                'schema': before.schemaVersion,
              }),
            ),
          )
          .toString();
      return GeneratedCleanupSnapshot._(entry, before, signature, _identity);
    }

    final result = await read();
    active();
    // Preview does not hold a transaction or writer lock. Any intervening
    // change invalidates review; the future commit rechecks inside a transaction.
    await requireUnchanged(result);
    return result;
  }
}
