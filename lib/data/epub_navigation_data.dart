part of 'reader_store.dart';

extension EpubNavigationStore on ReaderStore {
  Future<bool> hasEpubNavigation(int book) async =>
      (await customSelect(
        'SELECT version FROM epub_navigation_state WHERE book_id=?',
        variables: [Variable(book)],
      ).getSingleOrNull())?.read<int>('version') ==
      1;

  Future<void> clearEpubNavigation(int book) => transaction(() async {
    for (final table in [
      'epub_links',
      'epub_navigation',
      'epub_anchors',
      'epub_navigation_state',
      'epub_documents',
    ]) {
      await customStatement('DELETE FROM $table WHERE book_id=?', [book]);
    }
  });
  Future<void> _createEpubNavigationTables() async {
    await customStatement('''CREATE TABLE IF NOT EXISTS epub_documents (
      id INTEGER PRIMARY KEY,book_id INTEGER NOT NULL REFERENCES books(id) ON DELETE CASCADE,
      path TEXT NOT NULL CHECK(length(path)>0 AND length(path)<=4096),
      UNIQUE(book_id,path),UNIQUE(book_id,id))''');
    await customStatement(
      '''CREATE TABLE IF NOT EXISTS epub_anchors (
      book_id INTEGER NOT NULL,document_id INTEGER NOT NULL,
      fragment TEXT NOT NULL CHECK(length(fragment)<=1024),
      start INTEGER NOT NULL CHECK(start>=0),PRIMARY KEY(book_id,document_id,fragment),
      FOREIGN KEY(book_id,document_id) REFERENCES epub_documents(book_id,id) ON DELETE CASCADE) WITHOUT ROWID''',
    );
    await customStatement(
      '''CREATE TABLE IF NOT EXISTS epub_links (
      id INTEGER PRIMARY KEY,book_id INTEGER NOT NULL,
      source_document_id INTEGER NOT NULL,target_document_id INTEGER NOT NULL,
      start INTEGER NOT NULL CHECK(start>=0),end INTEGER NOT NULL CHECK(end>=start),
      fragment TEXT NOT NULL CHECK(length(fragment)<=1024),
      noteref INTEGER NOT NULL CHECK(noteref IN (0,1)),
      FOREIGN KEY(book_id,source_document_id) REFERENCES epub_documents(book_id,id) ON DELETE CASCADE,
      FOREIGN KEY(book_id,target_document_id) REFERENCES epub_documents(book_id,id) ON DELETE CASCADE)''',
    );
    await customStatement(
      'CREATE INDEX IF NOT EXISTS epub_link_source ON epub_links(book_id,start,id)',
    );
    await customStatement(
      '''CREATE TABLE IF NOT EXISTS epub_navigation (
      book_id INTEGER NOT NULL REFERENCES books(id) ON DELETE CASCADE,
      ordinal INTEGER NOT NULL CHECK(ordinal>=0 AND ordinal<20000),
      parent INTEGER CHECK(parent<ordinal),depth INTEGER NOT NULL CHECK(depth>=0 AND depth<32),
      title TEXT NOT NULL CHECK(length(title)>0 AND length(title)<=200),
      document_id INTEGER,fragment TEXT,
      CHECK((document_id IS NULL AND fragment IS NULL) OR (document_id IS NOT NULL AND fragment IS NOT NULL)),
      PRIMARY KEY(book_id,ordinal),
      FOREIGN KEY(book_id,parent) REFERENCES epub_navigation(book_id,ordinal) ON DELETE CASCADE,
      FOREIGN KEY(book_id,document_id) REFERENCES epub_documents(book_id,id) ON DELETE CASCADE) WITHOUT ROWID''',
    );
    await customStatement(
      'CREATE INDEX IF NOT EXISTS epub_navigation_parent ON epub_navigation(book_id,parent,ordinal)',
    );
    await customStatement('''CREATE TABLE IF NOT EXISTS epub_navigation_state (
      book_id INTEGER PRIMARY KEY REFERENCES books(id) ON DELETE CASCADE,
      version INTEGER NOT NULL,notice TEXT NOT NULL)''');
  }

  void _validateEpubTarget(EpubTarget target) {
    if (target.document.isEmpty ||
        target.document.length > 4096 ||
        target.document.startsWith('/') ||
        target.document.split('/').any((s) => s == '.' || s == '..') ||
        RegExp(r'[\\:\x00-\x1f\x7f]').hasMatch(target.document) ||
        target.fragment.length > 1024 ||
        RegExp(r'[\x00-\x1f\x7f]').hasMatch(target.fragment)) {
      throw ArgumentError('书内位置不合法');
    }
  }

  Future<Map<String, int>> _epubDocumentIds(
    int book,
    Iterable<String> paths,
  ) async {
    final names = paths.toSet().toList(), result = <String, int>{};
    for (var at = 0; at < names.length; at += 128) {
      final chunk = names.sublist(at, (at + 128).clamp(0, names.length));
      for (final name in chunk) {
        _validateEpubTarget(EpubTarget(name));
      }
      await batch((b) {
        for (final name in chunk) {
          b.customStatement(
            'INSERT OR IGNORE INTO epub_documents(book_id,path) VALUES(?,?)',
            [book, name],
          );
        }
      });
      final rows = await customSelect(
        'SELECT id,path FROM epub_documents WHERE book_id=? '
        'AND path IN (${List.filled(chunk.length, '?').join(',')})',
        variables: [Variable(book), ...chunk.map(Variable.new)],
      ).get();
      for (final row in rows) {
        result[row.read<String>('path')] = row.read<int>('id');
      }
    }
    return result;
  }

  Future<void> addEpubAnchors(int book, List<EpubAnchor> anchors) =>
      transaction(() async {
        if (anchors.length > 256) throw ArgumentError('书内位置批次过大');
        for (final anchor in anchors) {
          _validateEpubTarget(anchor.target);
          if (anchor.offset < 0) throw ArgumentError('书内位置越界');
        }
        final documents = await _epubDocumentIds(
          book,
          anchors.map((a) => a.target.document),
        );
        await batch((b) {
          for (final anchor in anchors) {
            // Duplicate publication IDs resolve to the first authored location.
            b.customStatement(
              'INSERT OR IGNORE INTO epub_anchors VALUES(?,?,?,?)',
              [
                book,
                documents[anchor.target.document],
                anchor.target.fragment,
                anchor.offset,
              ],
            );
          }
        });
      });

  Future<void> addEpubLinks(int book, List<EpubLink> links) =>
      transaction(() async {
        if (links.length > 256) throw ArgumentError('书内链接批次过大');
        for (final link in links) {
          _validateEpubTarget(EpubTarget(link.sourceDocument));
          _validateEpubTarget(link.target);
          if (link.start < 0 || link.end < link.start) {
            throw ArgumentError('书内链接范围越界');
          }
        }
        final documents = await _epubDocumentIds(
          book,
          links.expand((l) => [l.sourceDocument, l.target.document]),
        );
        await batch((b) {
          for (final link in links) {
            b.customStatement(
              '''INSERT INTO epub_links
          (book_id,source_document_id,target_document_id,start,end,fragment,noteref)
          VALUES(?,?,?,?,?,?,?)''',
              [
                book,
                documents[link.sourceDocument],
                documents[link.target.document],
                link.start,
                link.end,
                link.target.fragment,
                link.noteref ? 1 : 0,
              ],
            );
          }
        });
      });

  Future<void> finishEpubNavigation(
    int book,
    List<EpubNavEntry> entries,
    String notice,
  ) => transaction(() async {
    if (entries.length > 20000 || notice.length > 500) {
      throw ArgumentError('书籍目录过大');
    }
    final units = (await customSelect(
      'SELECT units FROM books WHERE id=?',
      variables: [Variable(book)],
    ).getSingle()).read<int>('units');
    final bad = await customSelect(
      '''SELECT 1 FROM epub_anchors WHERE book_id=? AND start>?
      UNION ALL SELECT 1 FROM epub_links WHERE book_id=? AND end>? LIMIT 1''',
      variables: [
        Variable(book),
        Variable(units),
        Variable(book),
        Variable(units),
      ],
    ).get();
    if (bad.isNotEmpty) throw StateError('书内位置与正文范围不一致');
    final paths = <String>[];
    for (var i = 0; i < entries.length; i++) {
      final e = entries[i];
      if (e.ordinal != i ||
          e.parent != null && (e.parent! < 0 || e.parent! >= i) ||
          e.depth != (e.parent == null ? 0 : entries[e.parent!].depth + 1) ||
          e.depth >= 32 ||
          e.title.trim().isEmpty ||
          e.title.length > 200) {
        throw ArgumentError('书籍目录层级不合法');
      }
      if (e.target != null) {
        _validateEpubTarget(e.target!);
        paths.add(e.target!.document);
      }
    }
    final documents = await _epubDocumentIds(book, paths);
    await customStatement('DELETE FROM epub_navigation WHERE book_id=?', [
      book,
    ]);
    await batch((b) {
      for (final e in entries) {
        b.customStatement('INSERT INTO epub_navigation VALUES(?,?,?,?,?,?,?)', [
          book,
          e.ordinal,
          e.parent,
          e.depth,
          e.title,
          e.target == null ? null : documents[e.target!.document],
          e.target?.fragment,
        ]);
      }
    });
    await customStatement(
      'INSERT OR REPLACE INTO epub_navigation_state VALUES(?,1,?)',
      [book, notice],
    );
  });

  Future<int?> epubDocumentId(int book, String document) async =>
      (await customSelect(
        'SELECT id FROM epub_documents WHERE book_id=? AND path=?',
        variables: [Variable(book), Variable(document)],
      ).getSingleOrNull())?.read<int>('id');

  Future<int?> resolveEpubTarget(int book, EpubTarget target) async {
    _validateEpubTarget(target);
    return (await customSelect(
      '''SELECT a.start FROM epub_anchors a JOIN epub_documents d
      ON d.id=a.document_id AND d.book_id=a.book_id WHERE a.book_id=? AND d.path=? AND a.fragment=?''',
      variables: [
        Variable(book),
        Variable(target.document),
        Variable(target.fragment),
      ],
    ).getSingleOrNull())?.read<int>('start');
  }

  Future<ChapterEntry?> epubChapterAt(
    int book,
    EpubTarget target,
    int offset,
  ) async {
    final row = await customSelect(
      '''SELECT c.* FROM chapters c WHERE c.book_id=? AND c.start<=?
      AND (c.end>? OR c.end=?)
      AND EXISTS(SELECT 1 FROM epub_chapter_documents m WHERE m.book_id=c.book_id
        AND m.chapter_ordinal=c.ordinal AND m.document=?)
      ORDER BY (c.start=? AND c.end=?) DESC,(c.start=? AND c.end>c.start) DESC,c.ordinal LIMIT 1''',
      variables: [
        Variable(book),
        Variable(offset),
        Variable(offset),
        Variable(offset),
        Variable(target.document),
        Variable(offset),
        Variable(offset),
        Variable(offset),
      ],
    ).getSingleOrNull();
    return row == null ? null : _chapter(row, policy: await filterPolicy(book));
  }

  Future<List<EpubLinkSpan>> epubLinkSpans(
    int book,
    int start,
    int end, {
    int? chapterOrdinal,
  }) async {
    if (start < 0 || end < start) throw ArgumentError('书内范围不合法');
    final members = chapterOrdinal == null
        ? ''
        : """ AND EXISTS(
      SELECT 1 FROM epub_documents d JOIN epub_chapter_documents m
      ON m.book_id=d.book_id AND m.document=d.path
      WHERE d.id=epub_links.source_document_id AND d.book_id=epub_links.book_id AND m.chapter_ordinal=?)""";
    return [
      for (final row in await customSelect(
        '''SELECT id,start,end,source_document_id,noteref
      FROM epub_links WHERE book_id=? AND start<=? AND end>=? $members ORDER BY start,id LIMIT 8192''',
        variables: [
          Variable(book),
          Variable(end),
          Variable(start),
          if (chapterOrdinal != null) Variable(chapterOrdinal),
        ],
      ).get())
        EpubLinkSpan(
          row.read<int>('id'),
          row.read<int>('start'),
          row.read<int>('end'),
          row.read<int>('source_document_id'),
          row.read<int>('noteref') == 1,
        ),
    ];
  }

  Future<EpubLink?> loadEpubLink(int book, EpubLinkSpan span) async {
    final row = await customSelect(
      '''SELECT l.*,s.path source_path,t.path target_path
      FROM epub_links l JOIN epub_documents s ON s.id=l.source_document_id
      JOIN epub_documents t ON t.id=l.target_document_id
      WHERE l.book_id=? AND l.id=? AND l.start=? AND l.end=? AND l.source_document_id=?''',
      variables: [
        Variable(book),
        Variable(span.id),
        Variable(span.start),
        Variable(span.end),
        Variable(span.documentId),
      ],
    ).getSingleOrNull();
    return row == null
        ? null
        : EpubLink(
            row.read<int>('start'),
            row.read<int>('end'),
            EpubTarget(
              row.read<String>('target_path'),
              row.read<String>('fragment'),
            ),
            noteref: row.read<int>('noteref') == 1,
            sourceDocument: row.read<String>('source_path'),
          );
  }

  Future<List<EpubNavNode>> epubNavigationPage(
    int book, {
    int after = -1,
    int limit = 100,
  }) async {
    if (after < -1 || limit < 1 || limit > 100) {
      throw ArgumentError('目录分页参数不合法');
    }
    final policy = await filterPolicy(book);
    return [
      for (final r in await customSelect(
        '''SELECT n.*,d.path,a.start source_start,
      EXISTS(SELECT 1 FROM epub_navigation c WHERE c.book_id=n.book_id AND c.parent=n.ordinal) has_children
      FROM epub_navigation n LEFT JOIN epub_documents d ON d.id=n.document_id
      LEFT JOIN epub_anchors a ON a.book_id=n.book_id AND a.document_id=n.document_id AND a.fragment=n.fragment
      WHERE n.book_id=? AND n.ordinal>? ORDER BY n.ordinal LIMIT ?''',
        variables: [Variable(book), Variable(after), Variable(limit)],
      ).get())
        EpubNavNode(
          EpubNavEntry(
            r.read<int>('ordinal'),
            r.readNullable<int>('parent'),
            r.read<int>('depth'),
            _chapterTitle(r.read<String>('title'), policy),
            r.readNullable<String>('path') == null
                ? null
                : EpubTarget(
                    r.read<String>('path'),
                    r.read<String>('fragment'),
                  ),
          ),
          r.readNullable<int>('source_start'),
          r.read<int>('has_children') == 1,
        ),
    ];
  }
}
