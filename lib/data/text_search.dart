import 'dart:math' as math;

import 'package:drift/drift.dart';

import '../core/read_scope.dart';
import '../core/text_blocks.dart';
import 'reader_store.dart';
export '../core/read_scope.dart' show subtractRanges;

class TextSearchAccess {
  const TextSearchAccess({
    required this.bookId,
    required this.position,
    this.strict = true,
    this.historical = false,
    this.visible = const [],
  });
  final int bookId, position;
  final bool strict, historical;
  final List<SourceRange> visible;
}

class TextSearchHit {
  const TextSearchHit(this.start, this.end, this.excerpt);
  final int start, end;
  final SourceSelection excerpt;
}

class TextSearchPage {
  const TextSearchPage(this.hits, this.nextOffset);
  final List<TextSearchHit> hits;
  final int? nextOffset;
}

extension LiteralBookSearch on ReaderStore {
  /// Scan at most eight canonical blocks at a time. No whole-book string, FTS
  /// copy, arbitrary regex or unread text in strict-mode result snippets.
  Future<TextSearchPage> searchText(
    TextSearchAccess access,
    String query, {
    int after = 0,
    int limit = 20,
    bool caseSensitive = false,
    bool Function()? cancelled,
    void Function(int, int)? onProgress,
  }) async {
    if (query.isEmpty ||
        query.length > 128 ||
        after < 0 ||
        limit < 1 ||
        limit > 50) {
      throw ArgumentError('查找文本须为 1–128 字符，每页最多 50 条');
    }
    final book = await customSelect(
      'SELECT units,kind FROM books WHERE id=?',
      variables: [Variable(access.bookId)],
    ).getSingleOrNull();
    if (book == null || !['text', 'pdf'].contains(book.read<String>('kind'))) {
      throw StateError('当前书籍不支持文本查找');
    }
    final units = book.read<int>('units');
    if (after >= units) return const TextSearchPage([], null);
    final matcher = RegExp(
      RegExp.escape(query),
      caseSensitive: caseSensitive,
      unicode: true,
    );
    var ordinal = await ordinalAt(access.bookId, after), minimum = after;
    var scanAt = after;
    var carry = '', carryStart = 0;
    final hits = <TextSearchHit>[];
    var progressAt = DateTime.now();
    while (true) {
      if (cancelled?.call() == true) throw StateError('查找已暂停');
      if (access.strict) {
        int? useful;
        if (access.historical || scanAt < access.position) {
          final next = await customSelect(
            'SELECT start FROM read_ranges WHERE book_id=? AND end>? ${access.historical ? '' : 'AND start<?'} ORDER BY start LIMIT 1',
            variables: [
              Variable(access.bookId),
              Variable(scanAt),
              if (!access.historical) Variable(access.position),
            ],
          ).getSingleOrNull();
          if (next != null) useful = math.max(scanAt, next.read<int>('start'));
        }
        for (final r in access.visible) {
          if (r.end <= scanAt) continue;
          final candidate = math.max(scanAt, r.start);
          if (useful == null || candidate < useful) useful = candidate;
        }
        if (useful == null) break;
        if (useful > scanAt) {
          ordinal = await ordinalAt(access.bookId, useful);
          carry = '';
        }
      }
      final rows = await customSelect(
        'SELECT ordinal,start,body FROM blocks WHERE book_id=? AND ordinal>=? ORDER BY ordinal LIMIT 8',
        variables: [Variable(access.bookId), Variable(ordinal)],
      ).get();
      if (rows.isEmpty) break;
      final start = carry.isEmpty ? rows.first.read<int>('start') : carryStart;
      final text = carry + rows.map((r) => r.read<String>('body')).join();
      final end = start + text.length;
      scanAt = end;
      final actual = access.strict
          ? await readRanges(access.bookId, start, end)
          : <SourceRange>[];
      final allowed = subtractRanges(
        access.strict
            ? [
                ...access.visible,
                for (final r in actual)
                  if (access.historical || r.start < access.position)
                    SourceRange(
                      r.start,
                      access.historical
                          ? r.end
                          : math.min(r.end, access.position),
                    ),
              ]
            : [SourceRange(start, end)],
        [
          ...await imageRanges(access.bookId, start, end),
          ...await filterRanges(access.bookId, start, end),
        ],
      );
      for (final match in matcher.allMatches(text)) {
        if (cancelled?.call() == true) throw StateError('查找已暂停');
        final a = start + match.start, z = start + match.end;
        if (a < minimum) continue;
        SourceRange? owner;
        for (final range in allowed) {
          if (range.start <= a && range.end >= z) {
            owner = range;
            break;
          }
        }
        if (owner == null) continue;
        if (hits.length == limit) return TextSearchPage(hits, hits.last.end);
        var left = math.max(start, math.max(owner.start, a - 60));
        var right = math.min(end, math.min(owner.end, z + 60));
        // Never split a UTF-16 surrogate pair at the preview edges.
        if (left > start &&
            text.codeUnitAt(left - start) >= 0xdc00 &&
            text.codeUnitAt(left - start) <= 0xdfff) {
          left++;
        }
        if (right < end &&
            right > start &&
            text.codeUnitAt(right - start) >= 0xdc00 &&
            text.codeUnitAt(right - start) <= 0xdfff) {
          right--;
        }
        hits.add(
          TextSearchHit(
            a,
            z,
            SourceSelection(
              access.bookId,
              left,
              right,
              text.substring(left - start, right - start),
            ),
          ),
        );
        minimum = z;
      }
      ordinal = rows.last.read<int>('ordinal') + 1;
      final retained = math.min(text.length, math.max(128, query.length - 1));
      carry = text.substring(text.length - retained);
      carryStart = end - retained;
      if (DateTime.now().difference(progressAt).inMilliseconds >= 100) {
        onProgress?.call(end, units);
        progressAt = DateTime.now();
      }
      await Future<void>.delayed(Duration.zero);
    }
    if (cancelled?.call() == true) throw StateError('查找已暂停');
    onProgress?.call(units, units);
    return TextSearchPage(hits, null);
  }
}
