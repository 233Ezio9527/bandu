part of 'reader_store.dart';

/// Existing books.id remains the immutable source identity used by every quote,
/// AI snapshot and read interval. This relationship supplies a logical book.
class BookVersionInfo {
  const BookVersionInfo(
    this.bookId,
    this.familyId,
    this.revision,
    this.currentBookId,
    this.created,
    this.parentBookId,
  );
  final int bookId, familyId, revision, currentBookId;
  final int? parentBookId;
  final String created;
  bool get isCurrent => bookId == currentBookId;
}

class SourceUpdateTarget {
  const SourceUpdateTarget(
    this.version,
    this.path,
    this.kind,
    this.fingerprint,
  );
  final BookVersionInfo version;
  final String path, kind;
  final OriginalFingerprintEntry fingerprint;
  bool sameIdentity(SourceUpdateTarget other) =>
      version.bookId == other.version.bookId &&
      version.familyId == other.version.familyId &&
      version.revision == other.version.revision &&
      path == other.path &&
      kind == other.kind &&
      fingerprint.format == other.fingerprint.format &&
      fingerprint.fingerprint == other.fingerprint.fingerprint;
}

extension BookVersions on ReaderStore {
  Future<void> _createBookVersions() async {
    await customStatement(
      '''CREATE TABLE IF NOT EXISTS book_families (
      id INTEGER PRIMARY KEY,current_book_id INTEGER UNIQUE REFERENCES books(id) ON DELETE SET NULL)''',
    );
    await customStatement('''CREATE TABLE IF NOT EXISTS book_versions (
      book_id INTEGER PRIMARY KEY REFERENCES books(id) ON DELETE CASCADE,
      family_id INTEGER NOT NULL REFERENCES book_families(id) ON DELETE CASCADE,
      revision INTEGER NOT NULL CHECK(revision>0),created TEXT NOT NULL,
      parent_book_id INTEGER REFERENCES books(id) ON DELETE SET NULL,
      UNIQUE(family_id,revision))''');
  }

  Future<void> _backfillBookVersions() async {
    // Used once when upgrading a pre-version library. Both new tables are empty.
    await customStatement(
      'INSERT INTO book_families(id,current_book_id) SELECT id,id FROM books',
    );
    await customStatement(
      "INSERT INTO book_versions SELECT id,id,1,'',NULL FROM books",
    );
  }

  Future<BookVersionInfo> bookVersion(int bookId) => transaction(() async {
    var row = await customSelect(
      '''SELECT v.*,f.current_book_id FROM book_versions v
      JOIN book_families f ON f.id=v.family_id WHERE v.book_id=?''',
      variables: [Variable(bookId)],
    ).getSingleOrNull();
    if (row == null) {
      if (await customSelect(
            'SELECT 1 FROM books WHERE id=?',
            variables: [Variable(bookId)],
          ).getSingleOrNull() ==
          null) {
        throw StateError('原文版本已不存在');
      }
      final family = await customInsert(
        'INSERT INTO book_families(current_book_id) VALUES(?)',
        variables: [Variable(bookId)],
      );
      await customStatement('INSERT INTO book_versions VALUES(?,?,1,?,NULL)', [
        bookId,
        family,
        DateTime.now().toUtc().toIso8601String(),
      ]);
      row = await customSelect(
        '''SELECT v.*,f.current_book_id FROM book_versions v
        JOIN book_families f ON f.id=v.family_id WHERE v.book_id=?''',
        variables: [Variable(bookId)],
      ).getSingle();
    }
    final current = row.readNullable<int>('current_book_id');
    if (current == null) throw StateError('书籍版本关系不完整');
    return BookVersionInfo(
      row.read<int>('book_id'),
      row.read<int>('family_id'),
      row.read<int>('revision'),
      current,
      row.read<String>('created'),
      row.readNullable<int>('parent_book_id'),
    );
  });

  Future<List<BookVersionInfo>> bookVersionPage(
    int bookId, {
    int? beforeRevision,
    int limit = 20,
  }) async {
    if (limit < 1 ||
        limit > 100 ||
        beforeRevision != null && beforeRevision < 1) {
      throw ArgumentError('版本分页参数无效');
    }
    final version = await bookVersion(bookId);
    return [
      for (final row in await customSelect(
        '''SELECT v.*,f.current_book_id FROM book_versions v
      JOIN book_families f ON f.id=v.family_id WHERE v.family_id=?
      ${beforeRevision == null ? '' : 'AND v.revision<?'} ORDER BY v.revision DESC LIMIT ?''',
        variables: [
          Variable(version.familyId),
          if (beforeRevision != null) Variable(beforeRevision),
          Variable(limit),
        ],
      ).get())
        BookVersionInfo(
          row.read<int>('book_id'),
          row.read<int>('family_id'),
          row.read<int>('revision'),
          row.read<int>('current_book_id'),
          row.read<String>('created'),
          row.readNullable<int>('parent_book_id'),
        ),
    ];
  }

  /// Captures a compare-and-publish target. File hashes must additionally be
  /// verified by the managed-file service before publishing; no filesystem I/O
  /// belongs inside this write transaction.
  Future<SourceUpdateTarget> sourceUpdateTarget(int bookId) async {
    await requireSourceAvailable(bookId);
    final version = await bookVersion(bookId);
    final row = await customSelect(
      '''SELECT b.*,COALESCE(m.trashed,0) trashed FROM books b
      LEFT JOIN book_library m ON m.book_id=b.id WHERE b.id=?''',
      variables: [Variable(bookId)],
    ).getSingle();
    final fingerprint = await originalFingerprint(bookId);
    if (!version.isCurrent ||
        row.read<String>('state') != 'ready' ||
        row.read<int>('trashed') != 0 ||
        fingerprint == null) {
      throw StateError('请选择已核验且不在回收站的当前原文版本');
    }
    return SourceUpdateTarget(
      version,
      row.read<String>('path'),
      row.read<String>('kind'),
      fingerprint,
    );
  }

  Future<BookVersionInfo> publishSourceVersion(
    SourceUpdateTarget target,
    int newBookId, {
    String cover = '',
    bool Function()? cancelled,
    SourceUpdateTarget? expectedIncoming,
  }) => transaction(() async {
    if (cancelled?.call() == true) throw ImportCancelled();
    if (newBookId == target.version.bookId ||
        cover.length > 200 ||
        cover.contains(RegExp(r'[/\\:\x00-\x1f]')) ||
        cover == '.' ||
        cover == '..') {
      throw ArgumentError('新版本或封面标识无效');
    }
    final old = await sourceUpdateTarget(target.version.bookId);
    if (!old.sameIdentity(target)) {
      throw StateError('当前原文版本已变化，未发布更新');
    }
    final next = await sourceUpdateTarget(newBookId);
    if (expectedIncoming != null && !next.sameIdentity(expectedIncoming)) {
      throw StateError('新文件身份已变化，未发布更新');
    }
    final count = await customSelect(
      'SELECT COUNT(*) n FROM book_versions WHERE family_id=?',
      variables: [Variable(next.version.familyId)],
    ).getSingle();
    if (next.version.familyId == old.version.familyId ||
        next.version.revision != 1 ||
        count.read<int>('n') != 1 ||
        next.kind != old.kind) {
      throw StateError('新文件不是可独立发布的同类原文');
    }
    if (next.fingerprint.format == old.fingerprint.format &&
        next.fingerprint.fingerprint == old.fingerprint.fingerprint) {
      throw StateError('文件完全相同，无需更新原文版本');
    }
    final last = (await customSelect(
      'SELECT MAX(revision) n FROM book_versions WHERE family_id=?',
      variables: [Variable(old.version.familyId)],
    ).getSingle()).read<int>('n');
    if (last >= 0x7fffffff) throw StateError('原文版本数量超出支持范围');
    await _inheritVersionSettings(old.version.bookId, newBookId, cover);
    if (cancelled?.call() == true) throw ImportCancelled();
    await customStatement(
      'UPDATE book_versions SET family_id=?,revision=?,parent_book_id=? WHERE book_id=?',
      [old.version.familyId, last + 1, old.version.bookId, newBookId],
    );
    await customStatement('DELETE FROM book_families WHERE id=?', [
      next.version.familyId,
    ]);
    await customStatement(
      'UPDATE book_families SET current_book_id=? WHERE id=?',
      [newBookId, old.version.familyId],
    );
    // Existing artifacts stay bound to their original books.id. Never copy read
    // intervals, quotes, paid outputs, in-flight work or conversation branches.
    await customStatement(
      """UPDATE analysis_jobs SET status='paused',updated=?
      WHERE book_id IN (SELECT book_id FROM book_versions WHERE family_id=? AND book_id<>?)
      AND status IN ('preparing','waiting','running')""",
      [
        DateTime.now().toUtc().toIso8601String(),
        old.version.familyId,
        newBookId,
      ],
    );
    final published = await bookVersion(newBookId);
    if (cancelled?.call() == true) throw ImportCancelled();
    return published;
  });

  Future<void> _inheritVersionSettings(
    int oldId,
    int nextId,
    String cover,
  ) async {
    Map<String, dynamic> decode(String raw) {
      if (raw.length > 262144) throw const FormatException('原书设置过长，未发布更新');
      final value = jsonDecode(raw);
      if (value is! Map<String, dynamic>) throw const FormatException('原书设置无效');
      return value;
    }

    final previous = await customSelect(
      'SELECT config FROM reading_options WHERE book_id=?',
      variables: [Variable(oldId)],
    ).getSingleOrNull();
    final incoming = await customSelect(
      'SELECT config FROM reading_options WHERE book_id=?',
      variables: [Variable(nextId)],
    ).getSingleOrNull();
    final options = previous == null
        ? <String, dynamic>{}
        : decode(previous.read<String>('config'));
    for (final key in [
      'importEncoding',
      'pdfPage',
      'pdfAnchor',
      'comicAnchor',
      'epubVisualPosition',
      'graphViewport',
      'graphPageEnd',
    ]) {
      options.remove(key);
    }
    // The newly decoded file owns its source-specific import information.
    if (incoming != null) {
      options.addAll(decode(incoming.read<String>('config')));
    }
    await customStatement(
      'INSERT OR REPLACE INTO reading_options VALUES(?,?)',
      [nextId, jsonEncode(options)],
    );
    await customStatement(
      '''INSERT OR REPLACE INTO companion_settings SELECT ?,config FROM companion_settings WHERE book_id=?''',
      [nextId, oldId],
    );
    await customStatement(
      '''INSERT OR REPLACE INTO analysis_settings(book_id,mode,focus) SELECT ?,mode,focus FROM analysis_settings WHERE book_id=?''',
      [nextId, oldId],
    );
    await customStatement(
      'UPDATE books SET title=(SELECT title FROM books WHERE id=?) WHERE id=?',
      [oldId, nextId],
    );
    await customStatement(
      '''INSERT OR REPLACE INTO book_library(book_id,group_name,tags,cover,sort_key,trashed,author,content_type,last_read)
      SELECT ?,COALESCE(m.group_name,''),COALESCE(m.tags,'[]'),?,COALESCE(m.sort_key,-CAST(b.id AS REAL)),0,
      COALESCE(m.author,''),COALESCE(m.content_type,CASE WHEN b.kind='comic' THEN 'comic' ELSE 'novel' END),COALESCE(m.last_read,0)
      FROM books b LEFT JOIN book_library m ON m.book_id=b.id WHERE b.id=?''',
      [nextId, cover, oldId],
    );
    await customStatement('DELETE FROM shelf_tags WHERE book_id=?', [nextId]);
    await customStatement(
      'INSERT INTO shelf_tags SELECT ?,tag FROM shelf_tags WHERE book_id=?',
      [nextId, oldId],
    );
    final state = await readingState(oldId);
    await saveReadingState(
      nextId,
      ReadingState(fontSize: state.fontSize),
      recordRead: false,
    );
  }

  Future<void> cleanupEmptyBookFamilies() => customStatement(
    '''DELETE FROM book_families
    WHERE NOT EXISTS(SELECT 1 FROM book_versions v WHERE v.family_id=book_families.id)''',
  );
}
