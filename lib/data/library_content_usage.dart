import 'dart:io';

import 'package:drift/drift.dart';
import 'package:path/path.dart' as p;

import 'reader_store.dart';

const databaseContentCategories = [
  '正文',
  '章节与排版',
  '收录的 Markdown 图片',
  '解析资料',
  '解释与聊天版本',
  '灵感与历史',
  '报告',
  '本地检索内容',
  '阅读记录与设置',
  '全库设置与其他记录',
];
const databaseContentScopes = ['书架当前原文', '保留旧版', '回收站', '全库公共记录'];

/// Stored UTF-8 TEXT/BLOB payloads only, never SQLite file/page allocation.
/// Each stored row belongs to one category and one scope. Shared snapshots are
/// stored copies and count where stored; FTS shadow/index bytes stay exclusively
/// in the physical database total. This table must not be added to disk usage.
class LibraryContentUsage {
  LibraryContentUsage(Map<String, Map<String, int>> values)
    : categories = Map.unmodifiable({
        for (final entry in values.entries)
          entry.key: Map<String, int>.unmodifiable(entry.value),
      });
  final Map<String, Map<String, int>> categories;
  int get total => categories.values.fold(
    0,
    (n, scopes) => n + scopes.values.fold(0, (a, b) => a + b),
  );
  int scopeBytes(String scope) =>
      categories.values.fold(0, (n, values) => n + (values[scope] ?? 0));
}

const _categories = {
  'blocks': '正文',
  'chapter_undo_meta': '章节与排版',
  'chapters': '章节与排版',
  'chapter_undo': '章节与排版',
  'epub_chapter_documents': '章节与排版',
  'epub_chapter_documents_undo': '章节与排版',
  'epub_runs': '章节与排版',
  'epub_documents': '章节与排版',
  'epub_anchors': '章节与排版',
  'epub_links': '章节与排版',
  'epub_navigation': '章节与排版',
  'epub_navigation_state': '章节与排版',
  'markdown_blocks': '章节与排版',
  'markdown_assets': '收录的 Markdown 图片',
  'comic_pages': '章节与排版',
  'pdf_documents': '章节与排版',
  'pdf_pages': '章节与排版',
  'recall_chunks': '本地检索内容',
  'analysis_search': '本地检索内容',
  'analysis_settings': '解析资料',
  'analysis_jobs': '解析资料',
  'analysis_segments': '解析资料',
  'analysis_outputs': '解析资料',
  'analysis_facts': '解析资料',
  'ai_explanations': '解释与聊天版本',
  'ai_drafts': '解释与聊天版本',
  'reports': '报告',
  'report_nodes': '报告',
  'report_versions': '报告',
  'ideas': '灵感与历史',
  'idea_runs': '灵感与历史',
  'idea_revisions': '灵感与历史',
  'idea_tags': '灵感与历史',
  'idea_drafts': '灵感与历史',
  'idea_summary_edits': '灵感与历史',
};

const _owners = {
  'books': 't.id',
  'idea_summary_edits': '(SELECT book_id FROM idea_runs WHERE id=t.run_id)',
  'report_nodes': '(SELECT book_id FROM reports WHERE id=t.report_id)',
  'report_versions': '''(SELECT r.book_id FROM report_nodes n
    JOIN reports r ON r.id=n.report_id WHERE n.id=t.node_id)''',
  'analysis_segments': '(SELECT book_id FROM analysis_jobs WHERE id=t.job_id)',
  'analysis_outputs': '''(SELECT j.book_id FROM analysis_segments s
    JOIN analysis_jobs j ON j.id=s.job_id WHERE s.id=t.segment_id)''',
  'analysis_facts': '''(SELECT j.book_id FROM analysis_outputs o
    JOIN analysis_segments s ON s.id=o.segment_id
    JOIN analysis_jobs j ON j.id=s.job_id WHERE o.id=t.output_id)''',
  'idea_revisions': '(SELECT book_id FROM ideas WHERE id=t.idea_id)',
  'idea_tags': '(SELECT book_id FROM ideas WHERE id=t.idea_id)',
  'ai_drafts': '(SELECT book_id FROM ai_explanations WHERE id=t.topic_id)',
  'idea_drafts': '''CASE
    WHEN t.name LIKE 'new:'||CAST(CAST(substr(t.name,5) AS INTEGER) AS TEXT)||':%'
      THEN CAST(substr(t.name,5) AS INTEGER)
    WHEN t.name='summary:'||CAST(CAST(substr(t.name,9) AS INTEGER) AS TEXT)
      THEN CAST(substr(t.name,9) AS INTEGER)
    WHEN t.name='edit:'||CAST(CAST(substr(t.name,6) AS INTEGER) AS TEXT)
      THEN (SELECT book_id FROM ideas WHERE id=CAST(substr(t.name,6) AS INTEGER))
    ELSE COALESCE((SELECT book_id FROM ideas WHERE t.name='reply:'||id),
      (SELECT book_id FROM idea_runs WHERE t.name='summary-edit:'||id)) END''',
};

/// Every query returns numeric aggregates; neither a body nor an image BLOB is
/// selected into Dart. Schema metadata discovers TEXT/BLOB columns, so newly
/// added app settings remain accounted for without counting FTS shadows twice.
class LibraryContentUsageReader {
  LibraryContentUsageReader(this.store);
  final ReaderStore store;

  /// Metadata is paged; shared physical originals receive one winning scope.
  /// A current in-shelf head wins over retained versions, which win over trash.
  Future<LibrarySourceFileAttribution> sources(Directory root) async {
    final result = <String, String>{};
    final priorities = <String, int>{}, references = <String, int>{};
    var after = '', first = true;
    final originals = p.normalize(p.absolute(p.join(root.path, 'originals')));
    while (true) {
      final rows = await store
          .customSelect(
            '''SELECT b.path,
        max(CASE WHEN COALESCE(h.trashed,m.trashed,0)<>0 THEN 0
          WHEN v.book_id IS NULL OR f.current_book_id=b.id THEN 2 ELSE 1 END) priority,
        count(*) refs FROM books b LEFT JOIN book_library m ON m.book_id=b.id
        LEFT JOIN book_versions v ON v.book_id=b.id
        LEFT JOIN book_families f ON f.id=v.family_id
        LEFT JOIN book_library h ON h.book_id=f.current_book_id
        WHERE b.path${first ? '>=' : '>'}? COLLATE ${Platform.isWindows ? 'NOCASE' : 'BINARY'}
        GROUP BY b.path COLLATE ${Platform.isWindows ? 'NOCASE' : 'BINARY'}
        ORDER BY b.path COLLATE ${Platform.isWindows ? 'NOCASE' : 'BINARY'} LIMIT 100''',
            variables: [Variable(after)],
          )
          .get();
      if (rows.isEmpty) break;
      for (final row in rows) {
        final name = p.normalize(p.absolute(row.read<String>('path')));
        if (!p.equals(p.dirname(name), originals)) continue;
        final key = Platform.isWindows ? name.toLowerCase() : name;
        final priority = row.read<int>('priority');
        if (priority > (priorities[key] ?? -1)) {
          priorities[key] = priority;
          result[key] = switch (priority) {
            2 => '当前原文（含共享）',
            1 => '仅旧版原文',
            _ => '仅回收站原文',
          };
        }
        references[key] = (references[key] ?? 0) + row.read<int>('refs');
      }
      after = rows.last.read<String>('path');
      first = false;
    }
    return LibrarySourceFileAttribution(
      Map.unmodifiable(result),
      references.values.where((n) => n > 1).length,
    );
  }

  Future<LibraryContentUsage> all({bool Function()? cancelled}) async {
    final values = {
      for (final category in databaseContentCategories)
        category: {for (final scope in databaseContentScopes) scope: 0},
    };
    await _measure(null, (category, scope, bytes) {
      values[category]![scope] = values[category]![scope]! + bytes;
    }, cancelled);
    return LibraryContentUsage(values);
  }

  Future<Map<String, int>> book(int bookId) async {
    final values = {
      for (final category in databaseContentCategories) category: 0,
    };
    await _measure(bookId, (category, _, bytes) {
      values[category] = values[category]! + bytes;
    }, null);
    return Map.unmodifiable(values);
  }

  Future<void> _measure(
    int? bookId,
    void Function(String, String, int) add,
    bool Function()? cancelled,
  ) => store.transaction(() async {
    void check() {
      if (cancelled?.call() == true) throw StateError('存储统计已取消');
    }

    final tables = await store
        .customSelect(
          "SELECT name,sql FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%' ORDER BY name",
        )
        .get();
    final virtual = tables
        .where(
          (r) => (r.readNullable<String>('sql') ?? '').toUpperCase().contains(
            'CREATE VIRTUAL TABLE',
          ),
        )
        .map((r) => r.read<String>('name'))
        .toSet();
    for (final table in tables) {
      check();
      final name = table.read<String>('name');
      if (virtual.any((v) => name == v || name.startsWith('${v}_'))) continue;
      if (!RegExp(r'^[a-z_][a-z0-9_]*$').hasMatch(name)) continue;
      final columns = await store
          .customSelect('PRAGMA table_info($name)')
          .get();
      final text = columns
          .where(
            (c) =>
                ['TEXT', 'BLOB'].contains(c.read<String>('type').toUpperCase()),
          )
          .map((c) => c.read<String>('name'))
          .toList();
      if (text.isEmpty) continue;
      final expression = text
          .map(
            (n) => 'COALESCE(octet_length(t."${n.replaceAll('"', '""')}"),0)',
          )
          .join('+');
      final owned = columns.any((c) => c.read<String>('name') == 'book_id');
      final owner = _owners[name] ?? (owned ? 't.book_id' : 'NULL');
      final category = name == 'removed_generated'
          ? "CASE t.kind WHEN 'analysis_output' THEN '解析资料' WHEN 'report_version' THEN '报告' WHEN 'idea_run' THEN '灵感与历史' ELSE '解释与聊天版本' END"
          : "'${_categories[name] ?? (owner == 'NULL' ? '全库设置与其他记录' : '阅读记录与设置')}'";
      const scope =
          "CASE WHEN b.id IS NULL THEN '全库公共记录' WHEN COALESCE(h.trashed,m.trashed,0)<>0 THEN '回收站' WHEN f.current_book_id IS NOT NULL AND f.current_book_id<>b.id THEN '保留旧版' ELSE '书架当前原文' END";
      final rows = await store
          .customSelect(
            '''SELECT $category category,$scope scope,COALESCE(sum($expression),0) bytes
        FROM $name t LEFT JOIN books b ON b.id=$owner
        LEFT JOIN book_library m ON m.book_id=b.id
        LEFT JOIN book_versions v ON v.book_id=b.id
        LEFT JOIN book_families f ON f.id=v.family_id
        LEFT JOIN book_library h ON h.book_id=f.current_book_id
        ${bookId == null ? '' : 'WHERE b.id=?'} GROUP BY 1,2''',
            variables: [if (bookId != null) Variable(bookId)],
          )
          .get();
      for (final row in rows) {
        add(
          row.read<String>('category'),
          row.read<String>('scope'),
          row.read<int>('bytes'),
        );
      }
    }
    check();
  });
}

class LibrarySourceFileAttribution {
  const LibrarySourceFileAttribution(this.categories, this.sharedOriginalPaths);
  final Map<String, String> categories;
  final int sharedOriginalPaths;
}
