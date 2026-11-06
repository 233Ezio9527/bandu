part of 'reader_store.dart';

extension BookTextFilters on ReaderStore {
  Future<TextFilterPolicy> filterPolicy(int bookId) async {
    final row = await customSelect(
      '''SELECT o.config FROM books b
      LEFT JOIN reading_options o ON o.book_id=b.id WHERE b.id=? AND b.kind IN ('text','pdf') ''',
      variables: [Variable(bookId)],
    ).getSingleOrNull();
    final raw = row?.readNullable<String>('config');
    final config = raw == null
        ? const <String, dynamic>{}
        : jsonDecode(raw) as Map;
    final rules = config['textFilters'] as List? ?? const [];
    final key = jsonEncode(rules);
    final cached = _filterCache.remove(key);
    if (cached != null) {
      _filterCache[key] = cached;
      return cached;
    }
    final policy = TextFilterPolicy([
      for (final r in rules) TextFilterRule.fromJson(r as Map),
    ]);
    if (_filterCache.length >= 3) _filterCache.remove(_filterCache.keys.first);
    _filterCache[key] = policy;
    return policy;
  }

  Future<void> saveTextFilters(int bookId, List<TextFilterRule> rules) async {
    final nextPolicy = TextFilterPolicy(rules);
    await transaction(() async {
      final previousVersion = (await filterPolicy(bookId)).version;
      final book = await customSelect(
        'SELECT kind FROM books WHERE id=?',
        variables: [Variable(bookId)],
      ).getSingleOrNull();
      if (!['text', 'pdf'].contains(book?.read<String>('kind'))) {
        throw StateError('此书不支持文本过滤');
      }
      final row = await customSelect(
        'SELECT config FROM reading_options WHERE book_id=?',
        variables: [Variable(bookId)],
      ).getSingleOrNull();
      final config = row == null
          ? <String, dynamic>{}
          : jsonDecode(row.read<String>('config')) as Map;
      config['textFilters'] = rules.map((r) => r.toJson()).toList();
      await customStatement(
        'INSERT OR REPLACE INTO reading_options VALUES(?,?)',
        [bookId, jsonEncode(config)],
      );
      if (previousVersion != nextPolicy.version) await invalidateAnalysis(bookId);
    });
  }

  /// Include bounded neighbouring source so partial selections and storage
  /// boundaries cannot expose half of a literal match. Stored blocks begin and
  /// end on grapheme boundaries; returning whole edge blocks also preserves
  /// combining characters around matches.
  Future<List<SourceRange>> filterRanges(int bookId, int from, int to) async {
    if (to <= from) return const [];
    final policy = await filterPolicy(bookId);
    if (!policy.active) return const [];
    final margin = policy.maxLength - 1;
    final a = (from - margin).clamp(0, from), z = to + margin;
    final rows = await customSelect(
      '''SELECT start,body FROM blocks
      WHERE book_id=? AND start>=COALESCE((SELECT start FROM blocks WHERE book_id=? AND start<=? ORDER BY start DESC LIMIT 1),0)
      AND start<? ORDER BY start''',
      variables: [Variable(bookId), Variable(bookId), Variable(a), Variable(z)],
    ).get();
    if (rows.isEmpty) return const [];
    final start = rows.first.read<int>('start');
    final text = rows.map((r) => r.read<String>('body')).join();
    return [
      for (final h in policy.hidden(text, start: start))
        if (h.end > from && h.start < to)
          SourceRange(h.start.clamp(from, to), h.end.clamp(from, to)),
    ];
  }

  Future<SourceSelection> projectSource(SourceSelection source) async {
    final canonical = await selection(source.bookId, source.start, source.end);
    if (canonical.text != source.text) throw StateError('原文依据已变化');
    return canonical;
  }
}
