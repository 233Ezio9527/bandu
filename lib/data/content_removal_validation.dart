import 'package:sqlite3/sqlite3.dart';

import 'content_removal_schema.dart';

/// Validate data, not executable SQL. Archive inspection continues to reject
/// all triggers and views; ReaderStore installs guards from trusted app code.
void validateContentRemovals(Database db) {
  for (final table in const {
    'removed_generated': {
      'kind',
      'row_id',
      'book_id',
      'preview_sha256',
      'payload_bytes',
      'removed',
    },
    'removed_sources': {
      'book_id',
      'sha256',
      'bytes',
      'units',
      'blocks',
      'removed',
    },
  }.entries) {
    final columns = db.select('PRAGMA table_info(${table.key})');
    final names = columns.map((r) => r['name']).toSet();
    if (!names.containsAll(table.value)) {
      throw const FormatException('备份缺少清理状态结构');
    }
    final keys = {
      for (final row in columns)
        if (row['pk'] != 0) row['name']: row['pk'],
    };
    final expectedKeys = table.key == 'removed_generated'
        ? const {'kind': 1, 'row_id': 2}
        : const {'book_id': 1};
    final references = db.select('PRAGMA foreign_key_list(${table.key})');
    if (keys.length != expectedKeys.length ||
        expectedKeys.entries.any((e) => keys[e.key] != e.value) ||
        references.length != 1 ||
        references.single['table'] != 'books' ||
        references.single['from'] != 'book_id' ||
        references.single['to'] != 'id' ||
        references.single['on_delete'] != 'CASCADE') {
      throw const FormatException('备份中的清理身份约束缺失');
    }
  }
  final kinds = generatedRemovalKinds.map((kind) => "'$kind'").join(',');
  if (db.select(
    '''SELECT 1 FROM removed_generated WHERE
      typeof(kind)<>'text' OR kind NOT IN ($kinds)
      OR typeof(row_id)<>'integer' OR row_id<=0 OR typeof(book_id)<>'integer' OR book_id<=0
      OR typeof(preview_sha256)<>'text' OR length(preview_sha256)<>64 OR preview_sha256 GLOB '*[^0-9a-f]*'
      OR typeof(payload_bytes)<>'integer' OR payload_bytes<0
      OR typeof(removed)<>'text' OR length(trim(removed)) NOT BETWEEN 1 AND 100 LIMIT 1''',
  ).isNotEmpty) {
    throw const FormatException('备份中的成果清理身份无效');
  }
  for (final entry in generatedRemovalShapes.entries) {
    final shape = entry.value;
    if (db
        .select(
          '''SELECT 1 FROM removed_generated c WHERE c.kind=? AND NOT EXISTS (
        SELECT 1 FROM ${shape.from} WHERE g.id=c.row_id
        AND ${shape.owner}=c.book_id AND ${shape.empty('g')}) LIMIT 1''',
          [entry.key],
        )
        .isNotEmpty) {
      throw const FormatException('备份清理记录与成果、来源或正文状态不一致');
    }
  }
  if (db.select('''SELECT 1 FROM removed_sources c
      LEFT JOIN books b ON b.id=c.book_id
      LEFT JOIN book_versions v ON v.book_id=c.book_id
      LEFT JOIN book_families family ON family.id=v.family_id
      LEFT JOIN original_fingerprints f ON f.book_id=c.book_id WHERE
      typeof(c.book_id)<>'integer' OR c.book_id<=0 OR b.id IS NULL OR b.state<>'ready'
      OR v.book_id IS NULL OR family.current_book_id IS NULL OR family.current_book_id=c.book_id
      OR typeof(c.sha256)<>'text' OR length(c.sha256)<>64 OR c.sha256 GLOB '*[^0-9a-f]*'
      OR typeof(c.bytes)<>'integer' OR c.bytes<0 OR typeof(c.units)<>'integer' OR c.units<0
      OR typeof(c.blocks)<>'integer' OR c.blocks<0
      OR typeof(c.removed)<>'text' OR length(trim(c.removed)) NOT BETWEEN 1 AND 100
      OR f.book_id IS NULL OR f.sha256<>c.sha256 OR f.bytes<>c.bytes
      OR b.units<>c.units OR b.blocks<>c.blocks LIMIT 1''').isNotEmpty) {
    throw const FormatException('备份中的旧来源清理身份或版本无效');
  }
  // A legitimate removed source cannot still carry canonical text/images or
  // the original-text recall index. Saved user excerpts are separate records.
  for (final table in removedSourcePayloadTables) {
    if (db
        .select(
          'SELECT 1 FROM $table t JOIN removed_sources c ON c.book_id=t.book_id LIMIT 1',
        )
        .isNotEmpty) {
      throw const FormatException('已清理的旧来源仍包含正文或图片索引');
    }
  }
  if (db.select('SELECT 1 FROM removed_sources LIMIT 1').isNotEmpty &&
      db.select(
        '''SELECT 1 FROM recall_fts f
        LEFT JOIN recall_chunks c ON c.id=f.rowid WHERE c.id IS NULL LIMIT 1''',
      ).isNotEmpty) {
    throw const FormatException('备份的原文检索索引含未登记的正文残留');
  }
}
