import 'dart:async';

import 'package:drift/drift.dart';

import '../core/read_scope.dart';
import 'reader_store.dart';

extension HighlightRanges on ReaderStore {
  /// Read only offsets, in bounded keyset batches. Merge as rows arrive instead
  /// of retaining quote bodies or all historical marks for a page.
  Future<List<SourceRange>> savedHighlightRanges(
    int bookId,
    int from,
    int to,
  ) async {
    if (from < 0 || to <= from || to - from > 262144) {
      throw ArgumentError('划线查询范围无效');
    }
    final result = <SourceRange>[];
    var cursorStart = -1, cursorId = 0;
    while (true) {
      final rows = await customSelect(
        '''SELECT id,start,end FROM quotes
        WHERE book_id=? AND start<? AND end>?
        AND (start>? OR (start=? AND id>?))
        ORDER BY start,id LIMIT 128''',
        variables: [
          Variable(bookId),
          Variable(to),
          Variable(from),
          Variable(cursorStart),
          Variable(cursorStart),
          Variable(cursorId),
        ],
      ).get();
      for (final row in rows) {
        cursorStart = row.read<int>('start');
        cursorId = row.read<int>('id');
        final a = cursorStart < from ? from : cursorStart;
        final rawEnd = row.read<int>('end'), z = rawEnd > to ? to : rawEnd;
        if (z <= a) continue;
        if (result.isNotEmpty && result.last.end >= a) {
          final old = result.removeLast();
          result.add(SourceRange(old.start, old.end > z ? old.end : z));
        } else {
          result.add(SourceRange(a, z));
        }
      }
      if (rows.length < 128) break;
      await Future<void>.delayed(Duration.zero);
    }
    return result;
  }
}
