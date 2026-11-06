part of 'reader_store.dart';

/// Quotes remain the canonical highlight store; metadata references them
/// without duplicating the selected body. IDs stay stable across pagination.
class ReadingMark {
  const ReadingMark({
    required this.id,
    required this.kind,
    required this.source,
    required this.label,
    required this.note,
    required this.created,
    required this.updated,
    this.quoteId,
  });
  final int id;
  final String kind, label, note, created, updated;
  final SourceSelection source;
  final int? quoteId;
}

extension ReadingMarks on ReaderStore {
  Future<void> _createReadingMarks() async {
    await customStatement('''CREATE TABLE reading_marks (
      id INTEGER PRIMARY KEY, book_id INTEGER NOT NULL REFERENCES books(id),
      kind TEXT NOT NULL CHECK(kind IN ('bookmark','highlight','note')),
      start INTEGER NOT NULL, end INTEGER NOT NULL, body TEXT NOT NULL,
      label TEXT NOT NULL DEFAULT '', note TEXT NOT NULL DEFAULT '',
      created TEXT NOT NULL, updated TEXT NOT NULL,
      quote_id INTEGER UNIQUE REFERENCES quotes(id),
      CHECK(start>=0 AND end>start),
      CHECK((kind='highlight' AND quote_id IS NOT NULL) OR
        (kind IN ('bookmark','note') AND quote_id IS NULL)))''');
    await customStatement(
      'CREATE INDEX marks_book ON reading_marks(book_id,id)',
    );
    await customStatement(
      'CREATE INDEX marks_kind ON reading_marks(book_id,kind,id)',
    );
    // Older highlights have no trustworthy creation date; preserve that fact.
    await customStatement(
      '''INSERT INTO reading_marks
      (book_id,kind,start,end,body,label,note,created,updated,quote_id)
      SELECT book_id,'highlight',start,end,'','','','','',id FROM quotes ORDER BY id''',
    );
  }

  Future<int> addReadingMark(
    SourceSelection source, {
    required String kind,
    String label = '',
    String note = '',
  }) async {
    _validateMark(kind, label, note);
    if (kind == 'highlight') throw ArgumentError('划线请使用保存划线入口');
    if (source.text.isEmpty || source.text.length > 32768) {
      throw ArgumentError('标记选文长度应为 1–32768 UTF-16 单元');
    }
    return transaction(() async {
      final canonical = await selection(
        source.bookId,
        source.start,
        source.end,
      );
      if (canonical.text != source.text) throw StateError('标记与原文不匹配');
      if (canonical.displayText.trim().isEmpty) {
        throw StateError('选文已被全部过滤，未保存标记');
      }
      final now = DateTime.now().toUtc().toIso8601String();
      return customInsert(
        '''INSERT INTO reading_marks
        (book_id,kind,start,end,body,label,note,created,updated)
        VALUES(?,?,?,?,?,?,?,?,?)''',
        variables: [
          Variable(source.bookId),
          Variable(kind),
          Variable(source.start),
          Variable(source.end),
          Variable(source.text),
          Variable(label.trim()),
          Variable(note.trim()),
          Variable(now),
          Variable(now),
        ],
      );
    });
  }

  void _validateMark(String kind, String label, String note) {
    if (!['bookmark', 'highlight', 'note'].contains(kind) ||
        label.length > 120 ||
        note.length > 8000 ||
        (kind == 'note' && note.trim().isEmpty)) {
      throw ArgumentError('名称最多 120 字，笔记最多 8000 字；阅读笔记不能为空');
    }
  }

  Future<List<ReadingMark>> readingMarks(
    int bookId, {
    String? kind,
    int? before,
  }) async {
    if (kind != null && !['bookmark', 'highlight', 'note'].contains(kind)) {
      throw ArgumentError('标记类型无效');
    }
    final rows = await customSelect(
      '''SELECT m.*,COALESCE(q.body,m.body) source_body
      FROM reading_marks m LEFT JOIN quotes q ON q.id=m.quote_id
      WHERE m.book_id=? ${kind == null ? '' : 'AND m.kind=?'}
      ${before == null ? '' : 'AND m.id<?'} ORDER BY m.id DESC LIMIT 20''',
      variables: [
        Variable(bookId),
        if (kind != null) Variable(kind),
        if (before != null) Variable(before),
      ],
    ).get();
    final result = <ReadingMark>[];
    for (final row in rows) {
      final start = row.read<int>('start'), end = row.read<int>('end');
      result.add(
        ReadingMark(
          id: row.read<int>('id'),
          kind: row.read<String>('kind'),
          source: SourceSelection(
            bookId,
            start,
            end,
            row.read<String>('source_body'),
            hidden: await filterRanges(bookId, start, end),
          ),
          label: row.read<String>('label'),
          note: row.read<String>('note'),
          created: row.read<String>('created'),
          updated: row.read<String>('updated'),
          quoteId: row.readNullable<int>('quote_id'),
        ),
      );
    }
    return result;
  }

  Future<void> editReadingMark(
    int bookId,
    int id, {
    required String label,
    required String note,
  }) async {
    await transaction(() async {
      final row = await customSelect(
        'SELECT kind FROM reading_marks WHERE book_id=? AND id=?',
        variables: [Variable(bookId), Variable(id)],
      ).getSingleOrNull();
      if (row == null) throw StateError('标记已不存在');
      _validateMark(row.read<String>('kind'), label, note);
      await customStatement(
        'UPDATE reading_marks SET label=?,note=?,updated=? WHERE book_id=? AND id=?',
        [
          label.trim(),
          note.trim(),
          DateTime.now().toUtc().toIso8601String(),
          bookId,
          id,
        ],
      );
    });
  }

  Future<void> deleteReadingMark(int bookId, int id) async {
    await transaction(() async {
      final row = await customSelect(
        'SELECT quote_id FROM reading_marks WHERE book_id=? AND id=?',
        variables: [Variable(bookId), Variable(id)],
      ).getSingleOrNull();
      if (row == null) return;
      await customStatement(
        'DELETE FROM reading_marks WHERE book_id=? AND id=?',
        [bookId, id],
      );
      final quote = row.readNullable<int>('quote_id');
      if (quote != null) {
        await customStatement('DELETE FROM quotes WHERE book_id=? AND id=?', [
          bookId,
          quote,
        ]);
      }
    });
  }
}
