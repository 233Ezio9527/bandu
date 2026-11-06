part of 'reader_store.dart';

extension ReadMemoryIndex on ReaderStore {
  Future<void> _createRecallTables() async {
    await customStatement(
      'CREATE INDEX IF NOT EXISTS epub_image_offset ON epub_runs(book_id,start) WHERE image IS NOT NULL AND end>start',
    );
    await customStatement('''CREATE TABLE recall_chunks (
      id INTEGER PRIMARY KEY, book_id INTEGER NOT NULL REFERENCES books(id), ordinal INTEGER NOT NULL,
      start INTEGER NOT NULL, end INTEGER NOT NULL, body TEXT NOT NULL)''');
    await customStatement(
      'CREATE INDEX recall_book_block ON recall_chunks(book_id,ordinal)',
    );
    await customStatement(
      "CREATE VIRTUAL TABLE recall_fts USING fts5(tokens,content='')",
    );
    await customStatement('''CREATE TABLE recall_state (
      book_id INTEGER PRIMARY KEY REFERENCES books(id), next_offset INTEGER NOT NULL DEFAULT 0,
      complete INTEGER NOT NULL DEFAULT 0)''');
  }

  /// Positive image ranges are disjoint atomic canonical placeholders. Seek
  /// their predecessor instead of scanning all style runs before each page.
  Future<List<SourceRange>> imageRanges(int bookId, int start, int end) async {
    final rows = await customSelect(
      '''SELECT start,end FROM epub_runs WHERE book_id=? AND image IS NOT NULL AND end>start
      AND start=(SELECT MAX(start) FROM epub_runs WHERE book_id=? AND image IS NOT NULL AND end>start AND start<=?) AND end>?
      UNION ALL SELECT start,end FROM epub_runs WHERE book_id=? AND image IS NOT NULL AND end>start AND start>? AND start<? ORDER BY start''',
      variables: [
        Variable(bookId),
        Variable(bookId),
        Variable(start),
        Variable(start),
        Variable(bookId),
        Variable(start),
        Variable(end),
      ],
    ).get();
    return rows
        .map((r) => SourceRange(r.read<int>('start'), r.read<int>('end')))
        .toList();
  }

  Future<void> _dropRecallChunk(QueryRow row) async {
    await customStatement(
      "INSERT INTO recall_fts(recall_fts,rowid,tokens) VALUES('delete',?,?)",
      [row.read<int>('id'), recallTerms(row.read<String>('body')).join(' ')],
    );
    await customStatement('DELETE FROM recall_chunks WHERE id=?', [
      row.read<int>('id'),
    ]);
  }

  Future<void> _indexRecallBlock(int bookId, TextBlock block) async {
    final old = await customSelect(
      'SELECT id,body FROM recall_chunks WHERE book_id=? AND ordinal=?',
      variables: [Variable(bookId), Variable(block.ordinal)],
    ).get();
    for (final row in old) {
      await _dropRecallChunk(row);
    }
    final read = await readRanges(bookId, block.start, block.end);
    final images = await imageRanges(bookId, block.start, block.end);
    final allowed = <SourceRange>[];
    for (final range in read) {
      var from = range.start.clamp(block.start, block.end);
      final to = range.end.clamp(block.start, block.end);
      for (final image in images) {
        final a = image.start, z = image.end;
        if (a > from && a < to) allowed.add(SourceRange(from, a));
        if (z > from && a < to) from = z.clamp(from, to);
      }
      if (to > from) allowed.add(SourceRange(from, to));
    }
    for (final range in allowed) {
      final body = block.text.substring(
        range.start - block.start,
        range.end - block.start,
      );
      for (final source in recallSegments(bookId, range.start, body)) {
        final tokens = recallTerms(source.text).join(' ');
        if (tokens.isEmpty) continue;
        final id = await customInsert(
          'INSERT INTO recall_chunks(book_id,ordinal,start,end,body) VALUES(?,?,?,?,?)',
          variables: [
            Variable(bookId),
            Variable(block.ordinal),
            Variable(source.start),
            Variable(source.end),
            Variable(source.text),
          ],
        );
        await customStatement(
          'INSERT INTO recall_fts(rowid,tokens) VALUES(?,?)',
          [id, tokens],
        );
      }
    }
  }

  Future<void> refreshRecallBlocks(int bookId, List<SourceRange> ranges) async {
    final seen = <int>{};
    for (final range in ranges) {
      if (range.end <= range.start) continue;
      var ordinal = await ordinalAt(bookId, range.start);
      final last = await ordinalAt(bookId, range.end - 1);
      while (ordinal <= last) {
        final w = await window(bookId, ordinal, count: 8);
        if (w.blocks.isEmpty) break;
        for (final b in w.blocks) {
          if (b.ordinal > last) break;
          if (seen.add(b.ordinal)) await _indexRecallBlock(bookId, b);
        }
        ordinal = w.nextOrdinal;
      }
    }
  }

  /// Upgrade old read ranges lazily; skip unread blocks via the offset index.
  /// A stop leaves the committed cursor, so the next manual search can resume.
  Future<void> ensureRecallIndex(
    int bookId, {
    bool Function()? cancelled,
  }) async {
    await requireSourceAvailable(bookId);
    final running = _recallJobs[bookId];
    if (running != null) return running;
    final future = _buildRecallIndex(bookId, cancelled);
    _recallJobs[bookId] = future;
    try {
      await future;
    } finally {
      _recallJobs.remove(bookId);
    }
  }

  Future<void> _buildRecallIndex(int bookId, bool Function()? cancelled) async {
    await customStatement(
      'INSERT OR IGNORE INTO recall_state(book_id) VALUES(?)',
      [bookId],
    );
    while (true) {
      if (cancelled?.call() ?? false) throw StateError('已暂停本地检索，请手动重试');
      var done = false;
      await transaction(() async {
        final state = await customSelect(
          'SELECT * FROM recall_state WHERE book_id=?',
          variables: [Variable(bookId)],
        ).getSingle();
        if (state.read<int>('complete') == 1) {
          done = true;
          return;
        }
        final cursor = state.read<int>('next_offset');
        final ranges = await customSelect(
          '''SELECT start,end FROM read_ranges WHERE book_id=? AND start=(
          SELECT MAX(start) FROM read_ranges WHERE book_id=? AND start<=?) AND end>?
          UNION ALL SELECT start,end FROM read_ranges WHERE book_id=? AND start>? ORDER BY start LIMIT 1''',
          variables: [
            Variable(bookId),
            Variable(bookId),
            Variable(cursor),
            Variable(cursor),
            Variable(bookId),
            Variable(cursor),
          ],
        ).get();
        if (ranges.isEmpty) {
          await customStatement(
            'UPDATE recall_state SET complete=1 WHERE book_id=?',
            [bookId],
          );
          done = true;
          return;
        }
        final range = ranges.single;
        final start = range.read<int>('start').clamp(cursor, 1 << 60);
        final end = range.read<int>('end');
        final ordinal = await ordinalAt(bookId, start);
        final w = await window(bookId, ordinal, count: 8);
        var next = end;
        for (final b in w.blocks) {
          if (b.start >= end) break;
          await _indexRecallBlock(bookId, b);
          next = b.end;
        }
        if (next <= cursor) throw StateError('已读索引位置异常');
        await customStatement(
          'UPDATE recall_state SET next_offset=? WHERE book_id=?',
          [next, bookId],
        );
      });
      if (done) return;
      await Future<void>.delayed(Duration.zero);
    }
  }

  Future<List<SourceSelection>> searchRecall(
    RecallAccess access,
    String query, {
    int limit = 20,
    bool Function()? cancelled,
  }) async {
    final terms = recallTerms(query, limit: 24);
    if (terms.isEmpty) return [];
    await ensureRecallIndex(access.bookId, cancelled: cancelled);
    if (cancelled?.call() ?? false) throw StateError('已暂停本地检索');
    final rows = await customSelect(
      '''SELECT c.start,c.end,c.body FROM recall_fts
      JOIN recall_chunks c ON c.id=recall_fts.rowid
      WHERE recall_fts MATCH ? AND c.book_id=? ${access.historical ? '' : 'AND c.end<=?'}
      AND EXISTS(SELECT 1 FROM read_ranges r WHERE r.book_id=c.book_id AND r.start<=c.start AND r.end>=c.end)
      ORDER BY bm25(recall_fts),c.start DESC LIMIT ?''',
      variables: [
        Variable(terms.map((t) => '"${t.replaceAll('"', '""')}"').join(' OR ')),
        Variable(access.bookId),
        if (!access.historical) Variable(access.position),
        Variable(limit.clamp(1, 24)),
      ],
    ).get();
    final result = <SourceSelection>[];
    for (final row in rows) {
      if (cancelled?.call() == true) throw StateError('已暂停本地检索');
      final source = await selection(
        access.bookId,
        row.read<int>('start'),
        row.read<int>('end'),
      );
      final visibleTerms = recallTerms(source.displayText, limit: 4096).toSet();
      if (source.displayText.trim().isNotEmpty &&
          terms.any(visibleTerms.contains)) {
        result.add(source);
      }
    }
    return result;
  }

  Future<({int units, int ranges})> readStatistics(int bookId) async {
    final row = await customSelect(
      'SELECT COALESCE(SUM(end-start),0) AS units,COUNT(*) AS ranges FROM read_ranges WHERE book_id=?',
      variables: [Variable(bookId)],
    ).getSingle();
    return (units: row.read<int>('units'), ranges: row.read<int>('ranges'));
  }

  Future<void> clearRead(int bookId) => transaction(() async {
    final rows = await customSelect(
      'SELECT id,body FROM recall_chunks WHERE book_id=? ORDER BY id LIMIT 64',
      variables: [Variable(bookId)],
    ).get();
    var batch = rows;
    while (batch.isNotEmpty) {
      for (final row in batch) {
        await _dropRecallChunk(row);
      }
      batch = await customSelect(
        'SELECT id,body FROM recall_chunks WHERE book_id=? ORDER BY id LIMIT 64',
        variables: [Variable(bookId)],
      ).get();
    }
    await customStatement('DELETE FROM read_ranges WHERE book_id=?', [bookId]);
    await customStatement('DELETE FROM recall_state WHERE book_id=?', [bookId]);
  });
}
