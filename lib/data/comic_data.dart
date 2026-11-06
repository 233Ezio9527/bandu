part of 'reader_store.dart';

extension ComicData on ReaderStore {
  Future<void> _createComicTables() async {
    await customStatement('''CREATE TABLE comic_pages (
      book_id INTEGER NOT NULL REFERENCES books(id), ordinal INTEGER NOT NULL,
      name TEXT NOT NULL, header_offset INTEGER NOT NULL, data_offset INTEGER NOT NULL,
      compressed_bytes INTEGER NOT NULL, bytes INTEGER NOT NULL, crc32 INTEGER NOT NULL,
      method INTEGER NOT NULL, flags INTEGER NOT NULL, name_hash TEXT NOT NULL,
      PRIMARY KEY(book_id,ordinal)) WITHOUT ROWID''');
  }

  Future<void> saveComicIndex(
    int bookId,
    List<ComicPageRef> pages, {
    required String path,
  }) async {
    if (pages.isEmpty || pages.length > 100000) {
      throw const FormatException('漫画页数无效');
    }
    for (var i = 0; i < pages.length; i++) {
      final page = pages[i];
      if (page.ordinal != i ||
          page.headerOffset < 0 ||
          page.dataOffset <= page.headerOffset ||
          page.bytes < 0 ||
          page.compressedBytes < 0 ||
          ![0, 8].contains(page.method) ||
          page.flags & 1 != 0 ||
          !RegExp(r'^[0-9a-f]{64}$').hasMatch(page.nameHash) ||
          page.name.length > 4096 ||
          !comicImageName(page.name)) {
        throw const FormatException('漫画图片索引无效');
      }
    }
    await transaction(() async {
      final book = await customSelect(
        'SELECT kind,path,state FROM books WHERE id=?',
        variables: [Variable(bookId)],
      ).getSingleOrNull();
      if (book == null ||
          book.read<String>('kind') != 'comic' ||
          book.read<String>('path') != path ||
          ![
            'importing',
            'cancelled',
            'failed',
          ].contains(book.read<String>('state'))) {
        throw StateError('漫画来源已变化，未替换索引');
      }
      await customStatement('DELETE FROM comic_pages WHERE book_id=?', [
        bookId,
      ]);
      for (var start = 0; start < pages.length; start += 64) {
        await batch((b) {
          for (final page in pages.skip(start).take(64)) {
            b.customStatement(
              'INSERT INTO comic_pages VALUES(?,?,?,?,?,?,?,?,?,?,?)',
              [bookId, ...page.toRow()],
            );
          }
        });
      }
      await customStatement(
        'UPDATE books SET units=?,blocks=0,state=? WHERE id=?',
        [pages.length, 'ready', bookId],
      );
    });
  }

  Future<List<ComicPageRef>> comicPages(
    int bookId, {
    required int start,
    int count = 8,
  }) async {
    await requireSourceAvailable(bookId);
    if (start < 0 || count < 1 || count > 128) throw ArgumentError('漫画目录窗口无效');
    final rows = await customSelect(
      '''SELECT * FROM comic_pages
      WHERE book_id=? AND ordinal>=? ORDER BY ordinal LIMIT ?''',
      variables: [Variable(bookId), Variable(start), Variable(count)],
    ).get();
    return [
      for (final r in rows)
        ComicPageRef(
          ordinal: r.read<int>('ordinal'),
          name: r.read<String>('name'),
          headerOffset: r.read<int>('header_offset'),
          dataOffset: r.read<int>('data_offset'),
          compressedBytes: r.read<int>('compressed_bytes'),
          bytes: r.read<int>('bytes'),
          crc32: r.read<int>('crc32'),
          method: r.read<int>('method'),
          flags: r.read<int>('flags'),
          nameHash: r.read<String>('name_hash'),
        ),
    ];
  }
}
