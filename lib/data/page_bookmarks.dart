import 'dart:convert';

import 'package:drift/drift.dart';

import 'comic_options.dart';
import 'pdf_options.dart';
import 'reader_store.dart';

class PageBookmark {
  const PageBookmark({
    required this.id,
    required this.bookId,
    required this.kind,
    required this.page,
    required this.label,
    required this.note,
    required this.anchor,
  });
  final int id, bookId, page;
  final String kind, label, note;
  final Map<String, dynamic> anchor;
  PdfPosition get pdfPosition => PdfPosition.fromJson(anchor);
  ComicPosition get comicPosition => ComicPosition.fromJson(anchor);
}

/// Page bookmarks are independent of canonical text offsets, so scanned pages
/// and comic images can be bookmarked without inventing readable text ranges.
class PageBookmarkRepository {
  PageBookmarkRepository(this.store);
  final ReaderStore store;

  Future<void> _validate(
    int bookId,
    String kind,
    Map<String, dynamic> anchor,
  ) async {
    final book = await store
        .customSelect(
          'SELECT b.kind,b.units,d.pages FROM books b LEFT JOIN pdf_documents d ON d.book_id=b.id WHERE b.id=?',
          variables: [Variable(bookId)],
        )
        .getSingleOrNull();
    if (book == null ||
        book.read<String>('kind') != kind ||
        !['pdf', 'comic'].contains(kind)) {
      throw ArgumentError('此书不支持页书签');
    }
    final count = kind == 'comic'
        ? book.read<int>('units')
        : book.readNullable<int>('pages');
    final valid = kind == 'comic'
        ? ComicPosition.fromJson(anchor).validFor(count ?? 0)
        : count != null && PdfPosition.fromJson(anchor).validFor(count);
    if (!valid) throw ArgumentError('书签页面或位置无效，请等待页面载入');
  }

  Future<int> save({
    required int bookId,
    required String kind,
    required Map<String, dynamic> anchor,
    String label = '',
    String note = '',
  }) async {
    label = label.trim();
    note = note.trim();
    if (label.length > 120 || note.length > 8000) {
      throw ArgumentError('名称最多 120 字，附注最多 8000 字');
    }
    if (anchor['page'] is! int || !['pdf', 'comic'].contains(kind)) {
      throw ArgumentError('书签页面或类型无效');
    }
    final snapshot = kind == 'pdf'
        ? PdfPosition.fromJson(anchor).toJson()
        : ComicPosition.fromJson(anchor).toJson();
    return store.transaction(() async {
      await _validate(bookId, kind, snapshot);
      final page = snapshot['page'] as int;
      await store.customStatement(
        '''INSERT INTO page_bookmarks(book_id,kind,page,anchor,label,note)
      VALUES(?,?,?,?,?,?) ON CONFLICT(book_id,page) DO UPDATE SET
      anchor=excluded.anchor,label=excluded.label,note=excluded.note''',
        [bookId, kind, page, jsonEncode(snapshot), label, note],
      );
      return (await atPage(bookId, page))!.id;
    });
  }

  PageBookmark _read(QueryRow row) => PageBookmark(
    id: row.read<int>('id'),
    bookId: row.read<int>('book_id'),
    kind: row.read<String>('kind'),
    page: row.read<int>('page'),
    label: row.read<String>('label'),
    note: row.read<String>('note'),
    anchor: jsonDecode(row.read<String>('anchor')) as Map<String, dynamic>,
  );

  Future<PageBookmark?> atPage(int bookId, int page) async {
    final row = await store
        .customSelect(
          'SELECT * FROM page_bookmarks WHERE book_id=? AND page=?',
          variables: [Variable(bookId), Variable(page)],
        )
        .getSingleOrNull();
    return row == null ? null : _read(row);
  }

  Future<List<PageBookmark>> list(
    int bookId, {
    int offset = 0,
    int limit = 20,
  }) async {
    if (offset < 0 || limit < 1 || limit > 100) throw ArgumentError('书签分页无效');
    return (await store
            .customSelect(
              'SELECT * FROM page_bookmarks WHERE book_id=? ORDER BY page LIMIT ? OFFSET ?',
              variables: [Variable(bookId), Variable(limit), Variable(offset)],
            )
            .get())
        .map(_read)
        .toList();
  }

  Future<void> delete(int bookId, int id) => store.customStatement(
    'DELETE FROM page_bookmarks WHERE book_id=? AND id=?',
    [bookId, id],
  );
}
