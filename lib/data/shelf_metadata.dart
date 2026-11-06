part of 'reader_store.dart';

/// Renderer kind stays on books. These fields describe the logical content
/// shown on the shelf and do not change canonical source identities.
extension ShelfMetadata on ReaderStore {
  /// Content classification is independent of spoiler permission. Recheck the
  /// logical family's current policy immediately before using original text
  /// in AI, including when strict spoiler mode is disabled.
  Future<void> requireAiOriginalAllowed(int bookId) async {
    await requireSourceAvailable(bookId);
    final row = await customSelect(
      '''SELECT b.kind,
      COALESCE(m.content_type,CASE WHEN b.kind='comic' THEN 'comic' ELSE 'novel' END) content_type
      FROM books b LEFT JOIN book_versions v ON v.book_id=b.id
      LEFT JOIN book_families f ON f.id=v.family_id
      LEFT JOIN book_library m ON m.book_id=COALESCE(f.current_book_id,b.id)
      WHERE b.id=?''',
      variables: [Variable(bookId)],
    ).getSingleOrNull();
    if (row == null ||
        !['text', 'pdf'].contains(row.read<String>('kind')) ||
        row.read<String>('content_type') == 'comic') {
      throw StateError('漫画来源不参与 AI 解释与解析，个人点子和已有记录保留');
    }
  }

  Future<void> _createShelfMetadata() async {
    final columns = (await customSelect(
      'PRAGMA table_info(book_library)',
    ).get()).map((r) => r.read<String>('name')).toSet();
    final addType = !columns.contains('content_type');
    for (final entry in const {
      'author': "TEXT NOT NULL DEFAULT ''",
      'content_type': "TEXT NOT NULL DEFAULT 'novel' CHECK(content_type IN ('novel','comic','report'))",
      'last_read': 'INTEGER NOT NULL DEFAULT 0 CHECK(last_read>=0 AND last_read<=8640000000000000)',
    }.entries) {
      if (!columns.contains(entry.key)) {
        await customStatement(
          'ALTER TABLE book_library ADD COLUMN ${entry.key} ${entry.value}',
        );
      }
    }
    if (addType) {
      await customStatement(
        "UPDATE book_library SET content_type=CASE WHEN (SELECT kind FROM books WHERE id=book_id)='comic' THEN 'comic' ELSE 'novel' END",
      );
    }
    await customStatement(
      '''INSERT OR IGNORE INTO book_library(book_id,sort_key,content_type)
      SELECT id,-CAST(id AS REAL),CASE WHEN kind='comic' THEN 'comic' ELSE 'novel' END FROM books''',
    );
    final groups = (await customSelect(
      'PRAGMA table_info(shelf_groups)',
    ).get()).map((r) => r.read<String>('name')).toSet();
    if (!groups.contains('sort_key')) {
      await customStatement(
        'ALTER TABLE shelf_groups ADD COLUMN sort_key REAL NOT NULL DEFAULT 0',
      );
    }
    await customStatement(
      'CREATE INDEX IF NOT EXISTS library_type_order ON book_library(trashed,content_type,sort_key,book_id)',
    );
    await customStatement(
      'CREATE INDEX IF NOT EXISTS library_recent_order ON book_library(trashed,last_read DESC,book_id DESC)',
    );
  }

  Future<void> ensureShelfMetadata(int bookId) => customStatement(
    '''INSERT OR IGNORE INTO book_library(book_id,sort_key,content_type)
    SELECT id,-CAST(id AS REAL),CASE WHEN kind='comic' THEN 'comic' ELSE 'novel' END FROM books WHERE id=?''',
    [bookId],
  );

  Future<void> setShelfMetadata(
    int bookId, {
    String? author,
    String? contentType,
  }) async {
    if (author != null) {
      author = author.trim();
      if (author.length > 120 || author.contains(RegExp(r'[\x00-\x1f]'))) {
        throw ArgumentError('作者最多120字符，不能包含控制字符');
      }
    }
    if (contentType != null &&
        !const {'novel', 'comic', 'report'}.contains(contentType)) {
      throw ArgumentError('书籍分类无效');
    }
    await transaction(() async {
      final current = (await bookVersion(bookId)).currentBookId;
      await ensureShelfMetadata(current);
      if (author != null) {
        await customStatement(
          'UPDATE book_library SET author=? WHERE book_id=?',
          [author, current],
        );
      }
      if (contentType != null) {
        await customStatement(
          'UPDATE book_library SET content_type=? WHERE book_id=?',
          [contentType, current],
        );
      }
    });
  }

  Future<void> touchBookRead(int bookId, {int? atMillis}) async {
    final now = atMillis ?? DateTime.now().toUtc().millisecondsSinceEpoch;
    if (now < 0 || now > 8640000000000000) throw ArgumentError('阅读时间无效');
    await transaction(() async {
      final current = (await bookVersion(bookId)).currentBookId;
      await ensureShelfMetadata(current);
      await customStatement(
        'UPDATE book_library SET last_read=MAX(last_read,?) WHERE book_id=?',
        [now, current],
      );
    });
  }
}
