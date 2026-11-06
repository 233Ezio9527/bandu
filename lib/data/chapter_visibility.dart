import 'dart:convert';

import 'package:drift/drift.dart';

import '../core/epub_source.dart';
import '../core/read_scope.dart';
import 'reader_store.dart';

/// Only metadata and the indexed actual-read predecessor are queried. Visible
/// text is also readable; skipped gaps never become read merely by jumping.
Future<Set<int>> visibleChapterTitles(
  ReaderStore store,
  int bookId,
  List<ChapterEntry> entries, {
  required int ceiling,
  List<SourceRange> visible = const [],
}) async {
  if (entries.length > 200) throw ArgumentError('一次最多检查 200 个章节');
  if (entries.isEmpty) return {};
  final rows = await store
      .customSelect(
        '''WITH requested AS (
    SELECT CAST(json_extract(value,'\$[0]') AS INTEGER) start,
      CAST(json_extract(value,'\$[1]') AS INTEGER) end FROM json_each(?))
    SELECT start,COALESCE((SELECT r.end FROM read_ranges r WHERE r.book_id=?
      AND r.start<MIN(requested.end,?) ORDER BY r.start DESC LIMIT 1),0)>start readable
    FROM requested WHERE start<?''',
        variables: [
          Variable(
            jsonEncode([
              for (final e in entries) [e.start, e.end],
            ]),
          ),
          Variable(bookId),
          Variable(ceiling),
          Variable(ceiling),
        ],
      )
      .get();
  return {
    for (final row in rows)
      if (row.read<int>('readable') != 0) row.read<int>('start'),
    for (final entry in entries)
      if (visible.any((r) => r.end > entry.start && r.start < entry.end))
        entry.start,
  };
}
