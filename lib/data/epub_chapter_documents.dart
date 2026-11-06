part of 'reader_store.dart';

extension EpubChapterDocuments on ReaderStore {
  Future<void> _createEpubChapterDocuments() async {
    for (final table in [
      'epub_chapter_documents',
      'epub_chapter_documents_undo',
    ]) {
      await customStatement('''CREATE TABLE IF NOT EXISTS $table (
        book_id INTEGER NOT NULL REFERENCES books(id) ON DELETE CASCADE,
        chapter_ordinal INTEGER NOT NULL, document TEXT NOT NULL,
        PRIMARY KEY(book_id,chapter_ordinal,document)) WITHOUT ROWID''');
    }
    await customStatement(
      'CREATE INDEX IF NOT EXISTS epub_run_document_offset ON epub_runs(book_id,document,start,end)',
    );
    await customStatement(
      '''CREATE INDEX IF NOT EXISTS epub_chapter_document_lookup
      ON epub_chapter_documents(book_id,document,chapter_ordinal)''',
    );
  }

  /// Backfill legacy text merges from presentation intervals. Zero-unit
  /// documents at the same coordinate retain the original chapter path.
  Future<void> _backfillEpubChapterDocuments({int? bookId}) async {
    for (final pair in const [
      ['chapters', 'epub_chapter_documents'],
      ['chapter_undo', 'epub_chapter_documents_undo'],
    ]) {
      final where = bookId == null ? '' : ' AND c.book_id=?';
      await customStatement(
        '''INSERT OR IGNORE INTO ${pair[1]}
        SELECT c.book_id,c.ordinal,c.path FROM ${pair[0]} c
        JOIN books b ON b.id=c.book_id
        WHERE lower(b.path) LIKE '%.epub' AND length(c.path)>0$where''',
        [?bookId],
      );
      await customStatement(
        '''INSERT OR IGNORE INTO ${pair[1]}
        SELECT c.book_id,c.ordinal,r.document FROM ${pair[0]} c
        JOIN books b ON b.id=c.book_id JOIN epub_runs r ON r.book_id=c.book_id
        AND r.start>=COALESCE((SELECT start FROM epub_runs previous
          WHERE previous.book_id=c.book_id AND previous.start<c.start ORDER BY previous.start DESC LIMIT 1),0)
        AND r.start<c.end AND r.end>c.start
        WHERE lower(b.path) LIKE '%.epub' AND length(r.document)>0$where''',
        [?bookId],
      );
    }
  }

  Future<void> shiftEpubChapterDocuments(
    int bookId,
    int after,
    int delta,
  ) async {
    if (delta != 1 && delta != -1) throw ArgumentError('章节移动方向无效');
    await customStatement(
      '''UPDATE epub_chapter_documents
      SET chapter_ordinal=-chapter_ordinal-1 WHERE book_id=? AND chapter_ordinal>?''',
      [bookId, after],
    );
    await customStatement(
      '''UPDATE epub_chapter_documents
      SET chapter_ordinal=-chapter_ordinal-1+? WHERE book_id=? AND chapter_ordinal<0''',
      [delta, bookId],
    );
  }

  /// Keep only original member documents with content or anchors in each half.
  /// The INSERT is set-based, so a large merged chapter is not materialized in Dart.
  Future<void> splitEpubChapterDocuments(
    int bookId,
    ChapterEntry chapter,
    int offset,
  ) async {
    await shiftEpubChapterDocuments(bookId, chapter.ordinal, 1);
    await customStatement(
      '''INSERT INTO epub_chapter_documents
      SELECT book_id,?,document FROM epub_chapter_documents
      WHERE book_id=? AND chapter_ordinal=?''',
      [chapter.ordinal + 1, bookId, chapter.ordinal],
    );
    for (final half in [
      [chapter.ordinal, chapter.start, offset],
      [chapter.ordinal + 1, offset, chapter.end],
    ]) {
      await customStatement(
        '''WITH bounds(book,ordinal,lo,hi,last) AS (VALUES(?,?,?,?,?))
        DELETE FROM epub_chapter_documents AS m
        WHERE m.book_id=(SELECT book FROM bounds) AND m.chapter_ordinal=(SELECT ordinal FROM bounds)
        AND NOT EXISTS (SELECT 1 FROM epub_runs r,bounds v
          WHERE r.book_id=m.book_id AND r.document=m.document AND r.end>r.start AND r.start<v.hi AND r.end>v.lo)
        AND (EXISTS (SELECT 1 FROM epub_runs r WHERE r.book_id=m.book_id AND r.document=m.document AND r.end>r.start)
          OR (NOT EXISTS (SELECT 1 FROM epub_runs r,bounds v
            WHERE r.book_id=m.book_id AND r.document=m.document AND r.start=r.end AND r.start>=v.lo
            AND (r.start<v.hi OR (r.start=v.hi AND v.hi=v.last)))
          AND NOT EXISTS (SELECT 1 FROM epub_anchors a JOIN epub_documents d
            ON d.id=a.document_id AND d.book_id=a.book_id JOIN bounds v
            WHERE a.book_id=m.book_id AND d.path=m.document AND a.start>=v.lo
            AND (a.start<v.hi OR (a.start=v.hi AND v.hi=v.last)))))''',
        [bookId, half[0], half[1], half[2], chapter.end],
      );
    }
  }
}
