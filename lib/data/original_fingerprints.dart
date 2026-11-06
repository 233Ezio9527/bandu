part of 'reader_store.dart';

class OriginalFingerprintEntry {
  const OriginalFingerprintEntry(
    this.bookId,
    this.name,
    this.format,
    this.fingerprint,
  );
  final int bookId;
  final String name, format;
  final SourceFingerprint fingerprint;
}

class DuplicateOriginal {
  const DuplicateOriginal(this.book, this.trashed);
  final BookEntry book;
  final bool trashed;
}

extension OriginalFingerprints on ReaderStore {
  Future<void> _createOriginalFingerprints() async {
    await customStatement(
      '''CREATE TABLE original_fingerprints (
      book_id INTEGER PRIMARY KEY REFERENCES books(id), name TEXT NOT NULL,
      format TEXT NOT NULL, bytes INTEGER NOT NULL CHECK(bytes>=0), sha256 TEXT NOT NULL)''',
    );
    await customStatement(
      'CREATE INDEX original_fingerprint_lookup ON original_fingerprints(format,bytes,sha256,book_id)',
    );
  }

  void _checkFingerprint(String name, String format, SourceFingerprint value) {
    if (name.length > 1024 ||
        name.contains(RegExp(r'[\x00-\x1f]')) ||
        !['txt', 'md', 'epub', 'pdf', 'comic'].contains(format) ||
        value.bytes < 0 ||
        !RegExp(r'^[0-9a-f]{64}$').hasMatch(value.sha256)) {
      throw ArgumentError('原文件指纹或元数据无效');
    }
  }

  Future<void> saveOriginalFingerprint(
    int bookId,
    String name,
    String format,
    SourceFingerprint value,
  ) async {
    _checkFingerprint(name, format, value);
    await transaction(() async {
      final existing = await originalFingerprint(bookId);
      if (existing != null) {
        if (existing.format != format || existing.fingerprint != value) {
          throw StateError('原文件指纹已改变，不能覆盖旧原文身份');
        }
        return;
      }
      final book = await customSelect(
        'SELECT path,kind FROM books WHERE id=?',
        variables: [Variable(bookId)],
      ).getSingleOrNull();
      final kind = format == 'comic'
          ? 'comic'
          : format == 'pdf'
          ? 'pdf'
          : 'text';
      if (book == null ||
          book.read<String>('kind') != kind ||
          sourceFormatForName(book.read<String>('path')) != format) {
        throw StateError('原文件格式与书籍不匹配');
      }
      await customStatement(
        'INSERT INTO original_fingerprints VALUES(?,?,?,?,?)',
        [bookId, name, format, value.bytes, value.sha256],
      );
    });
  }

  Future<OriginalFingerprintEntry?> originalFingerprint(int bookId) async {
    final row = await customSelect(
      'SELECT * FROM original_fingerprints WHERE book_id=?',
      variables: [Variable(bookId)],
    ).getSingleOrNull();
    if (row == null) return null;
    return OriginalFingerprintEntry(
      bookId,
      row.read<String>('name'),
      row.read<String>('format'),
      SourceFingerprint(row.read<String>('sha256'), row.read<int>('bytes')),
    );
  }

  /// Return one candidate at a time so the importer can verify its managed
  /// file, handle the recycle bin explicitly, and continue past stale entries.
  Future<DuplicateOriginal?> duplicateOriginal(
    String format,
    SourceFingerprint value, {
    int afterBookId = 0,
    bool afterTrashed = false,
  }) async {
    _checkFingerprint('', format, value);
    const recycled = 'CASE WHEN COALESCE(m.trashed,0)=0 THEN 0 ELSE 1 END';
    final row = await customSelect(
      '''SELECT b.*,$recycled trashed FROM original_fingerprints f
      JOIN books b ON b.id=f.book_id LEFT JOIN book_library m ON m.book_id=b.id
      WHERE f.format=? AND f.bytes=? AND f.sha256=? AND b.state='ready'
      AND NOT EXISTS(SELECT 1 FROM removed_sources removed WHERE removed.book_id=b.id)
      AND ($recycled>? OR ($recycled=? AND b.id>?))
      ORDER BY trashed,b.id LIMIT 1''',
      variables: [
        Variable(format),
        Variable(value.bytes),
        Variable(value.sha256),
        Variable(afterTrashed ? 1 : 0),
        Variable(afterTrashed ? 1 : 0),
        Variable(afterBookId),
      ],
    ).getSingleOrNull();
    if (row == null) return null;
    return DuplicateOriginal(
      BookEntry(
        row.read<int>('id'),
        row.read<String>('title'),
        row.read<String>('path'),
        row.read<int>('units'),
        row.read<int>('blocks'),
        row.read<String>('state'),
        row.read<String>('kind'),
      ),
      row.read<int>('trashed') != 0,
    );
  }
}
