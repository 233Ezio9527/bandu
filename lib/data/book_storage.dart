import 'dart:io';
import 'dart:convert';

import 'package:drift/drift.dart';
import 'package:path/path.dart' as p;

import '../core/source_fingerprint.dart';
import 'reader_store.dart';
import 'library_content_usage.dart';
import 'shelf_repository.dart';

class BookStorageUsage {
  const BookStorageUsage(
    this.book,
    this.contentBytes,
    this.exclusiveFiles,
    this.sharedFiles,
    this.sharedFontBytes,
    this.cache,
    this.unavailable,
  );
  final ShelfBook book;

  /// UTF-8 text and stored BLOB payloads, excluding SQLite pages/index overhead.
  final Map<String, int> contentBytes;
  final int exclusiveFiles, sharedFiles, sharedFontBytes, unavailable;
  final BookCachePreview cache;
}

class BookCachePreview {
  const BookCachePreview(
    this.bookId,
    this.root,
    this.source,
    this.files,
    this.bytes,
    this.signature,
    this.affected,
  );
  final int bookId, files, bytes;
  final String root, source, signature;
  final List<String> affected;
}

class FamilyStorageUsage {
  const FamilyStorageUsage({
    required this.currentBookId,
    required this.versions,
    required this.contentBytes,
    required this.exclusiveFiles,
    required this.sharedFiles,
    required this.sharedFontBytes,
    required this.cacheBytes,
    required this.cacheFiles,
    required this.unavailable,
  });
  final int currentBookId,
      versions,
      exclusiveFiles,
      sharedFiles,
      sharedFontBytes,
      cacheBytes,
      cacheFiles,
      unavailable;
  final Map<String, int> contentBytes;
}

/// Read-only accounting uses SQL aggregates; source text and image BLOBs never
/// cross the database boundary. Cleanup is limited to two disposable caches.
class BookStorage {
  BookStorage(this.store, this.root);
  final ReaderStore store;
  final Directory root;

  String _fileKey(String path) {
    final normalized = p.normalize(p.absolute(path));
    return Platform.isWindows ? normalized.toLowerCase() : normalized;
  }

  /// SQLite NOCASE covers ASCII only. Compare bounded metadata pages with the
  /// same normalized Dart key used for physical accounting, including Unicode
  /// case and slash variants. No original body or image payload is selected.
  Future<int> _sourceReferences(
    String source, {
    int? outsideFamily,
    void Function()? check,
  }) async {
    final key = _fileKey(source);
    var after = 0, references = 0;
    while (true) {
      check?.call();
      final rows = await store
          .customSelect(
            '''SELECT id,path FROM books
        WHERE id>? ${outsideFamily == null ? '' : 'AND id NOT IN (SELECT book_id FROM book_versions WHERE family_id=?)'}
        ORDER BY id LIMIT 100''',
            variables: [
              Variable(after),
              if (outsideFamily != null) Variable(outsideFamily),
            ],
          )
          .get();
      if (rows.isEmpty) break;
      for (final row in rows) {
        if (_fileKey(row.read<String>('path')) == key) references++;
      }
      after = rows.last.read<int>('id');
    }
    return references;
  }

  /// Logical-book accounting is paged. Repeated original/cover paths within
  /// this family count once; references from other books remain shared.
  Future<FamilyStorageUsage> familyUsage(
    int bookId, {
    bool Function()? cancelled,
    void Function(int, int)? onProgress,
  }) async {
    void check() {
      if (cancelled?.call() == true) throw StateError('存储统计已取消');
    }

    check();
    final collation = Platform.isWindows ? ' COLLATE NOCASE' : '';
    final identity = await store.bookVersion(bookId);
    final family = identity.familyId;
    final total =
        (await store
                .customSelect(
                  'SELECT COUNT(*) n FROM book_versions WHERE family_id=?',
                  variables: [Variable(family)],
                )
                .getSingle())
            .read<int>('n');
    final content = <String, int>{};
    int? before;
    var done = 0;
    while (true) {
      check();
      final versions = await store.bookVersionPage(
        bookId,
        beforeRevision: before,
      );
      if (versions.isEmpty) break;
      for (final version in versions) {
        check();
        final measured = await usage(version.bookId);
        for (final item in measured.contentBytes.entries) {
          content[item.key] = (content[item.key] ?? 0) + item.value;
        }
        done++;
        onProgress?.call(done, total);
      }
      before = versions.last.revision;
    }
    var exclusive = 0,
        shared = 0,
        unavailable = 0,
        cacheBytes = 0,
        cacheFiles = 0;
    final countedFiles = <String>{};
    for (final cover in [false, true]) {
      var after = '';
      var firstPage = true;
      while (true) {
        check();
        final rows = await store
            .customSelect(
              cover
                  ? '''SELECT DISTINCT m.cover$collation name FROM book_library m JOIN book_versions v ON v.book_id=m.book_id
              WHERE v.family_id=? AND m.cover<>'' AND m.cover$collation${firstPage ? '>=' : '>'}? ORDER BY m.cover$collation LIMIT 20'''
                  : '''SELECT DISTINCT b.path$collation name FROM books b JOIN book_versions v ON v.book_id=b.id
              WHERE v.family_id=? AND b.path$collation${firstPage ? '>=' : '>'}? ORDER BY b.path$collation LIMIT 20''',
              variables: [Variable(family), Variable(after)],
            )
            .get();
        if (rows.isEmpty) break;
        for (final row in rows) {
          check();
          final name = row.read<String>('name');
          final path = cover ? p.join(root.path, 'covers', name) : name;
          if (!countedFiles.add(_fileKey(path))) continue;
          final valid = cover
              ? ShelfRepository.validCover(name)
              : p.equals(
                  p.dirname(p.normalize(p.absolute(path))),
                  p.normalize(p.absolute(p.join(root.path, 'originals'))),
                );
          var measured = false;
          if (valid && await _inside(path)) {
            try {
              if (await FileSystemEntity.type(path, followLinks: false) ==
                  FileSystemEntityType.file) {
                final outside = cover
                    ? await store
                              .customSelect(
                                '''SELECT 1 FROM book_library WHERE cover=?$collation AND book_id NOT IN
                      (SELECT book_id FROM book_versions WHERE family_id=?) LIMIT 1''',
                                variables: [Variable(name), Variable(family)],
                              )
                              .getSingleOrNull() !=
                          null
                    : await _sourceReferences(
                            name,
                            outsideFamily: family,
                            check: check,
                          ) >
                          0;
                final bytes = await File(path).length();
                if (!outside) {
                  exclusive += bytes;
                } else {
                  shared += bytes;
                }
                measured = true;
              }
            } on FileSystemException {
              /* Account as unavailable below. */
            }
          }
          if (!measured) unavailable++;
          if (!cover && valid) {
            await for (final file in _cacheFiles(path)) {
              check();
              try {
                cacheBytes += await file.length();
                cacheFiles++;
              } on FileSystemException {
                unavailable++;
              }
            }
          }
        }
        after = rows.last.read<String>('name');
        firstPage = false;
      }
    }
    var fonts = 0;
    for (final font in await store.localFonts()) {
      check();
      final used = await store
          .customSelect(
            '''SELECT 1 FROM reading_options o JOIN book_versions v ON v.book_id=o.book_id
        WHERE v.family_id=? AND instr(o.config,?)>0 LIMIT 1''',
            variables: [Variable(family), Variable(font.id)],
          )
          .getSingleOrNull();
      if (used != null) fonts += font.size;
    }
    check();
    final latest = await store.bookVersion(bookId);
    if (done != total ||
        latest.familyId != family ||
        latest.currentBookId != identity.currentBookId) {
      throw StateError('统计期间原文版本已变化，请刷新');
    }
    return FamilyStorageUsage(
      currentBookId: latest.currentBookId,
      versions: total,
      contentBytes: Map.unmodifiable(content),
      exclusiveFiles: exclusive,
      sharedFiles: shared,
      sharedFontBytes: fonts,
      cacheBytes: cacheBytes,
      cacheFiles: cacheFiles,
      unavailable: unavailable,
    );
  }

  Future<bool> _inside(String target) async {
    final base = p.normalize(p.absolute(root.path));
    final path = p.normalize(p.absolute(target));
    if (!p.isWithin(base, path)) return false;
    final physical = await root.resolveSymbolicLinks();
    var parent = p.dirname(path);
    while (!p.equals(parent, base)) {
      final type = await FileSystemEntity.type(parent, followLinks: false);
      if (type != FileSystemEntityType.notFound) {
        if (type != FileSystemEntityType.directory) return false;
        final resolved = await Directory(parent).resolveSymbolicLinks();
        if (!p.isWithin(physical, resolved)) return false;
      }
      final next = p.dirname(parent);
      if (next == parent) return false;
      parent = next;
    }
    return true;
  }

  Future<BookStorageUsage> usage(int bookId) async {
    final book = await ShelfRepository(store, root).byId(bookId);
    if (book == null) throw StateError('书籍已不存在');
    final result = await LibraryContentUsageReader(store).book(bookId);
    var exclusive = 0, shared = 0, unavailable = 0;
    Future<void> fileSize(
      String path,
      String query,
      String key, {
      bool original = false,
    }) async {
      if (!await _inside(path) ||
          await FileSystemEntity.type(path, followLinks: false) !=
              FileSystemEntityType.file) {
        unavailable++;
        return;
      }
      final refs = original
          ? await _sourceReferences(key)
          : (await store
                    .customSelect(query, variables: [Variable(key)])
                    .getSingle())
                .read<int>('n');
      final bytes = await File(path).length();
      if (refs > 1) {
        shared += bytes;
      } else {
        exclusive += bytes;
      }
    }

    final originals = p.normalize(p.absolute(p.join(root.path, 'originals')));
    final intentionallyMissing =
        await store.sourceRemoved(bookId) &&
        await FileSystemEntity.type(book.book.path, followLinks: false) ==
            FileSystemEntityType.notFound;
    if (intentionallyMissing) {
      // An intentionally removed historical original is distinct from a lost
      // current original. Remaining queued files still count when present.
    } else if (p.equals(
      p.dirname(p.normalize(p.absolute(book.book.path))),
      originals,
    )) {
      await fileSize(
        book.book.path,
        'SELECT count(*) n FROM books WHERE path=?${Platform.isWindows ? ' COLLATE NOCASE' : ''}',
        book.book.path,
        original: true,
      );
    } else {
      unavailable++;
    }
    if (book.cover.isNotEmpty && ShelfRepository.validCover(book.cover)) {
      await fileSize(
        p.join(root.path, 'covers', book.cover),
        'SELECT count(*) n FROM book_library WHERE cover=?${Platform.isWindows ? ' COLLATE NOCASE' : ''}',
        book.cover,
      );
    }
    var fontBytes = 0;
    for (final font in await store.localFonts()) {
      final used = await store
          .customSelect(
            'SELECT 1 FROM reading_options WHERE book_id=? AND instr(config,?)>0',
            variables: [Variable(bookId), Variable(font.id)],
          )
          .getSingleOrNull();
      if (used != null) fontBytes += font.size;
    }
    return BookStorageUsage(
      book,
      Map.unmodifiable(result),
      exclusive,
      shared,
      fontBytes,
      await previewCache(bookId),
      unavailable,
    );
  }

  Future<BookCachePreview> previewCache(int bookId) async {
    final book = await ShelfRepository(store, root).byId(bookId);
    if (book == null) throw StateError('书籍已不存在');
    final source = p.normalize(p.absolute(book.book.path));
    final originals = p.normalize(p.absolute(p.join(root.path, 'originals')));
    var count = 0, bytes = 0;
    final signature = SourceFingerprintBuilder();
    if (p.equals(p.dirname(source), originals)) {
      await for (final file in _cacheFiles(source)) {
        final stat = await file.stat();
        signature.add(
          utf8.encode(
            '${p.relative(file.path, from: root.path)}:${stat.size}:${stat.modified.microsecondsSinceEpoch}\n',
          ),
        );
        count++;
        bytes += stat.size;
      }
    }
    final affected = await store
        .customSelect(
          'SELECT title FROM books WHERE path=? ORDER BY id LIMIT 11',
          variables: [Variable(book.book.path)],
        )
        .get();
    return BookCachePreview(
      bookId,
      p.normalize(p.absolute(root.path)),
      source,
      count,
      bytes,
      signature.finish().sha256,
      [for (final row in affected) row.read<String>('title')],
    );
  }

  Stream<File> _cacheFiles(String source) async* {
    if (!p.equals(
      p.dirname(source),
      p.normalize(p.absolute(p.join(root.path, 'originals'))),
    )) {
      return;
    }
    for (final kind in ['.bandu-epub-cache', '.bandu-comic-cache']) {
      final base = p.join(root.path, 'originals', kind, p.basename(source));
      if (!await _inside(base) ||
          await FileSystemEntity.type(base, followLinks: false) !=
              FileSystemEntityType.directory) {
        continue;
      }
      await for (final entry in Directory(
        base,
      ).list(recursive: true, followLinks: false)) {
        if (entry is File && await _inside(entry.path)) yield entry;
      }
    }
  }

  Future<int> clearCache(BookCachePreview preview) async {
    if (!p.equals(preview.root, p.normalize(p.absolute(root.path)))) {
      throw StateError('缓存预览来自其他书库');
    }
    final current = await previewCache(preview.bookId);
    if (current.source != preview.source ||
        current.signature != preview.signature ||
        jsonEncode(current.affected) != jsonEncode(preview.affected) ||
        current.files != preview.files ||
        current.bytes != preview.bytes) {
      throw StateError('缓存已变化，请重新查看清理预览');
    }
    if (!await _inside(current.source) ||
        await FileSystemEntity.type(current.source, followLinks: false) !=
            FileSystemEntityType.file) {
      throw StateError('原文件缺失或不可用，暂不清理该书图片缓存');
    }
    var removed = 0;
    await for (final file in _cacheFiles(current.source)) {
      // Validate each final target again; never remove originals or links.
      if (await _inside(file.path) &&
          await FileSystemEntity.type(file.path, followLinks: false) ==
              FileSystemEntityType.file) {
        final bytes = await file.length();
        await file.delete();
        removed += bytes;
      }
    }
    return removed;
  }
}
