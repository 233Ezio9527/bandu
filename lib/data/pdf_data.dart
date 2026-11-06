part of 'reader_store.dart';

extension PdfTextData on ReaderStore {
  Future<T> withPdfIndexTask<T>(
    int bookId,
    void Function() cancel,
    Future<T> Function() action,
  ) async {
    await requireSourceAvailable(bookId);
    if (_closing != null || _transactionsClosed) throw StateError('书库正在关闭');
    if (_pdfJobs.containsKey(bookId)) throw StateError('本书已有文字索引任务');
    final done = Completer<void>();
    _pdfJobs[bookId] = done.future;
    _pdfCancels[bookId] = cancel;
    try {
      return await action();
    } finally {
      _pdfJobs.remove(bookId);
      _pdfCancels.remove(bookId);
      done.complete();
    }
  }

  Future<void> waitForPdfIndex(int bookId) async {
    await _pdfJobs[bookId];
  }

  Future<void> _createPdfTables() async {
    await customStatement('''CREATE TABLE pdf_documents (
      book_id INTEGER PRIMARY KEY REFERENCES books(id), pages INTEGER NOT NULL,
      indexed INTEGER NOT NULL DEFAULT 0, units INTEGER NOT NULL DEFAULT 0,
      blocks INTEGER NOT NULL DEFAULT 0, status TEXT NOT NULL, algorithm TEXT NOT NULL,
      source_path TEXT NOT NULL, error TEXT NOT NULL DEFAULT '')''');
    await customStatement('''CREATE TABLE pdf_pages (
      book_id INTEGER NOT NULL REFERENCES books(id), ordinal INTEGER NOT NULL,
      start INTEGER NOT NULL, end INTEGER NOT NULL, hash TEXT NOT NULL,
      width REAL NOT NULL, height REAL NOT NULL, rotation INTEGER NOT NULL,
      PRIMARY KEY(book_id,ordinal)) WITHOUT ROWID''');
    await customStatement(
      'CREATE INDEX pdf_source_offset ON pdf_pages(book_id,start,end)',
    );
  }

  Future<PdfIndexState?> pdfIndexState(int bookId) async {
    final row = await customSelect(
      'SELECT * FROM pdf_documents WHERE book_id=?',
      variables: [Variable(bookId)],
    ).getSingleOrNull();
    return row == null
        ? null
        : PdfIndexState(
            row.read<int>('pages'),
            row.read<int>('indexed'),
            row.read<int>('units'),
            row.read<int>('blocks'),
            row.read<String>('status'),
            row.read<String>('algorithm'),
            row.read<String>('source_path'),
            row.read<String>('error'),
          );
  }

  Future<PdfIndexState> preparePdfIndex(int bookId, String path, int pages) =>
      transaction(() async {
        if (pages < 1 || pages > 100000) {
          throw const FormatException('PDF 页数超出索引范围');
        }
        final book = await customSelect(
          'SELECT kind,path,units,blocks FROM books WHERE id=?',
          variables: [Variable(bookId)],
        ).getSingleOrNull();
        if (book == null ||
            book.read<String>('kind') != 'pdf' ||
            book.read<String>('path') != path) {
          throw StateError('PDF 来源发生变化');
        }
        final previous = await pdfIndexState(bookId);
        if (previous != null) {
          if (previous.source != path ||
              previous.pages != pages ||
              previous.algorithm != pdfTextAlgorithm ||
              previous.units != book.read<int>('units') ||
              previous.blocks != book.read<int>('blocks')) {
            throw StateError('PDF 文字索引与原书不匹配，未改写旧引用');
          }
          return previous;
        }
        if (book.read<int>('units') != 0 || book.read<int>('blocks') != 0) {
          throw StateError('PDF 已有未知格式的正文，未覆盖');
        }
        await customStatement(
          'INSERT INTO pdf_documents(book_id,pages,status,algorithm,source_path) VALUES(?,?,?,?,?)',
          [bookId, pages, 'pending', pdfTextAlgorithm, path],
        );
        return (await pdfIndexState(bookId))!;
      });

  Future<void> appendPdfPage(
    int bookId,
    String source,
    PdfCanonicalPage value,
  ) => transaction(() async {
    final state = await pdfIndexState(bookId);
    final book = await customSelect(
      'SELECT path,kind,units,blocks FROM books WHERE id=?',
      variables: [Variable(bookId)],
    ).getSingleOrNull();
    if (state == null ||
        book == null ||
        book.read<String>('kind') != 'pdf' ||
        book.read<String>('path') != source ||
        state.source != source ||
        state.units != book.read<int>('units') ||
        state.blocks != book.read<int>('blocks') ||
        state.algorithm != pdfTextAlgorithm ||
        state.indexed != value.page.ordinal ||
        value.page.start != state.units ||
        state.indexed >= state.pages ||
        !['pending', 'running', 'paused', 'failed'].contains(state.status)) {
      throw StateError('PDF 文字索引进度已变化，未覆盖已写入页面');
    }
    final blocks = value.blocks(state.blocks);
    for (var from = 0; from < blocks.length; from += 64) {
      await batch((b) {
        for (final block in blocks.skip(from).take(64)) {
          b.customStatement('INSERT INTO blocks VALUES(?,?,?,?)', [
            bookId,
            block.ordinal,
            block.start,
            block.text,
          ]);
        }
      });
    }
    final page = value.page;
    await customStatement('INSERT INTO pdf_pages VALUES(?,?,?,?,?,?,?,?)', [
      bookId,
      page.ordinal,
      page.start,
      page.end,
      page.hash,
      page.width,
      page.height,
      page.rotation,
    ]);
    final next = state.indexed + 1,
        unitEnd = page.unitEnd,
        blockEnd = state.blocks + blocks.length;
    await customStatement(
      'UPDATE pdf_documents SET indexed=?,units=?,blocks=?,status=?,error=? WHERE book_id=?',
      [
        next,
        unitEnd,
        blockEnd,
        next == state.pages ? 'complete' : 'running',
        '',
        bookId,
      ],
    );
    await customStatement('UPDATE books SET units=?,blocks=? WHERE id=?', [
      unitEnd,
      blockEnd,
      bookId,
    ]);
  });

  Future<void> pausePdfIndex(int bookId, {String error = ''}) async {
    if (error.length > 2000) error = error.substring(0, 2000);
    await customStatement(
      "UPDATE pdf_documents SET status=?,error=? WHERE book_id=? AND status<>'complete'",
      [error.isEmpty ? 'paused' : 'failed', error, bookId],
    );
  }

  Future<PdfIndexedPage?> pdfPage(int bookId, int ordinal) async {
    await requireSourceAvailable(bookId);
    final row = await customSelect(
      'SELECT * FROM pdf_pages WHERE book_id=? AND ordinal=?',
      variables: [Variable(bookId), Variable(ordinal)],
    ).getSingleOrNull();
    return row == null ? null : _pdfPage(row);
  }

  PdfIndexedPage _pdfPage(QueryRow row) => PdfIndexedPage(
    ordinal: row.read<int>('ordinal'),
    start: row.read<int>('start'),
    end: row.read<int>('end'),
    hash: row.read<String>('hash'),
    width: row.read<double>('width'),
    height: row.read<double>('height'),
    rotation: row.read<int>('rotation'),
  );
  Future<List<PdfIndexedPage>> pdfPagesForRange(
    int bookId,
    int start,
    int end,
  ) async {
    await requireSourceAvailable(bookId);
    if (start < 0 || end <= start || end - start > 32768) {
      throw ArgumentError('PDF 引用范围无效');
    }
    final rows = await customSelect(
      'SELECT * FROM pdf_pages WHERE book_id=? AND end>start AND end+1>? AND start<? ORDER BY ordinal LIMIT 129',
      variables: [Variable(bookId), Variable(start), Variable(end)],
    ).get();
    if (rows.length > 128) throw StateError('PDF 引用跨页过多，请缩短选区');
    return rows.map(_pdfPage).toList();
  }
}
