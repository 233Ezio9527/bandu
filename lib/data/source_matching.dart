import 'package:drift/drift.dart';

import '../core/text_blocks.dart';
import 'reader_store.dart';
import 'shelf_repository.dart';

enum SourceMatchStatus {
  matched,
  missing,
  ambiguous,
  tooShort,
  unsupported,
  filtered,
  outsideScope,
}

class SourceMatchResult {
  const SourceMatchResult(this.status, [this.source]);
  final SourceMatchStatus status;
  final SourceSelection? source;
}

/// Exact, case-sensitive, unique canonical text only. No proportional offsets,
/// fuzzy matching, punctuation removal or whole-book copies are used.
class SourceMatcher {
  const SourceMatcher(this.store, this.shelf);
  final ReaderStore store;
  final ShelfRepository shelf;

  Future<SourceMatchResult> matchCurrent(
    SourceSelection original, {
    required Future<bool> Function(SourceSelection) canUse,
    bool Function()? cancelled,
    void Function(int, int)? onProgress,
  }) async {
    void check() {
      if (cancelled?.call() == true) throw StateError('位置核对已取消');
    }

    check();
    if (original.text.length < 16) {
      return const SourceMatchResult(SourceMatchStatus.tooShort);
    }
    if (original.text.length > 8192) throw ArgumentError('每次最多核对 8192 个原文单位');
    final version = await store.bookVersion(original.bookId);
    final old = await shelf.byId(original.bookId),
        next = await shelf.byId(version.currentBookId);
    if (version.isCurrent ||
        old == null ||
        next == null ||
        old.trashed ||
        next.trashed ||
        old.book.kind != 'text' ||
        next.book.kind != 'text' ||
        next.book.state != 'ready') {
      return const SourceMatchResult(SourceMatchStatus.unsupported);
    }
    final canonical = await store.selection(
      original.bookId,
      original.start,
      original.end,
    );
    if (canonical.text != original.text) throw StateError('旧引用与原文不一致，未核对新版位置');
    if (canonical.displayText != canonical.text) {
      return const SourceMatchResult(SourceMatchStatus.filtered);
    }
    final query = canonical.text;
    var ordinal = 0, carry = '', scanned = 0;
    int? found;
    while (true) {
      check();
      final rows = await store
          .customSelect(
            'SELECT ordinal,start,body FROM blocks WHERE book_id=? AND ordinal>=? ORDER BY ordinal LIMIT 8',
            variables: [Variable(next.book.id), Variable(ordinal)],
          )
          .get();
      check();
      if (rows.isEmpty) break;
      final start = rows.first.read<int>('start') - carry.length;
      final text = carry + rows.map((r) => r.read<String>('body')).join();
      var at = text.indexOf(query);
      while (at >= 0) {
        final position = start + at;
        if (found != null && found != position) {
          return const SourceMatchResult(SourceMatchStatus.ambiguous);
        }
        found = position;
        at = text.indexOf(query, at + 1);
      }
      ordinal = rows.last.read<int>('ordinal') + 1;
      scanned = start + text.length;
      carry = text.substring(
        (text.length - query.length + 1).clamp(0, text.length),
      );
      onProgress?.call(scanned, next.book.units);
    }
    check();
    if (found == null) {
      return const SourceMatchResult(SourceMatchStatus.missing);
    }
    final matched = await store.selection(
      next.book.id,
      found,
      found + query.length,
    );
    if (matched.text != query) throw StateError('新版原文已变化，未执行跳转');
    if (matched.displayText != matched.text) {
      return const SourceMatchResult(SourceMatchStatus.filtered);
    }
    if (!await canUse(matched)) {
      return const SourceMatchResult(SourceMatchStatus.outsideScope);
    }
    check();
    final latest = await store.bookVersion(original.bookId);
    if (latest.currentBookId != next.book.id ||
        (await shelf.byId(next.book.id))?.trashed != false) {
      throw StateError('当前原文版本已变化，请重新核对');
    }
    return SourceMatchResult(SourceMatchStatus.matched, matched);
  }
}
