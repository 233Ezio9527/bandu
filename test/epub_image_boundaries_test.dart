import 'dart:io';

import 'package:bandu_reader/data/book_import.dart';
import 'package:bandu_reader/data/chapter_rules.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:flutter_test/flutter_test.dart';

import 'epub_ingest_test.dart' show fixture;
import 'epub_presentation_test.dart' show pixel;

void main() {
  late Directory root;
  late ReaderStore store;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('bandu-epub-images-');
    store = ReaderStore(File('${root.path}/reader.sqlite'));
  });
  tearDown(() async {
    await store.close();
    await root.delete(recursive: true);
  });
  const image =
      '<svg xmlns:xlink="http://www.w3.org/1999/xlink"><image xlink:href="../Images/cover.png"/></svg>';
  Future<int> import(List<String> docs) async {
    final file = await fixture(
      root,
      documents: docs,
      assets: {'OEBPS/Images/cover.png': pixel},
    );
    return (await BookImportJob(
      store,
      Directory('${root.path}/originals'),
    ).run('图片边界.epub', file.openRead())).bookId!;
  }

  test('SVG at the beginning of a text chapter and a final zero-text image page stay visible', () async {
    final id = await import(['$image<h1>正文</h1><p>银狐沿河前行。</p>', image]);
    final chapters = await store.chapters(id);
    expect(chapters, hasLength(2));
    final first = await store.chapterWindow(id, 0, chapters.first);
    expect(
      first.presentation.where((r) => r.image != null).map((r) => r.document),
      ['OEBPS/Text/第0.xhtml'],
    );
    final last = await store.chapterWindow(id, 0, chapters.last);
    expect(last.text, isEmpty);
    expect(
      last.presentation.where((r) => r.image != null).map((r) => r.document),
      ['OEBPS/Text/第1.xhtml'],
    );
    final book = (await store.books()).single;
    await store.transaction(() async {
      await store.saveReadingState(
        id,
        ReadingState(offset: book.units, chapterOrdinal: chapters.last.ordinal),
      );
      await store.recordReadingVisit(
        id,
        'eof-image',
        book.units,
        chapterOrdinal: chapters.last.ordinal,
      );
    });
    expect((await store.readingState(id)).offset, book.units);
    expect((await store.readingVisits(bookId: id)).single.position, book.units);
    await expectLater(
      store.recordReadingVisit(id, 'invalid-eof', book.units),
      throwsArgumentError,
    );
    await expectLater(
      store.recordReadingVisit(
        id,
        'wrong-chapter',
        book.units,
        chapterOrdinal: chapters.first.ordinal,
      ),
      throwsArgumentError,
    );
    await expectLater(
      store.recordReadingVisit(
        id,
        'past-eof',
        book.units + 1,
        chapterOrdinal: chapters.last.ordinal,
      ),
      throwsArgumentError,
    );
  });
  test('merging an independent image chapter preserves its image and original references', () async {
    final id = await import([image, '<h1>正文</h1><p>银狐沿河前行。</p>']);
    final book = (await store.books()).single,
        chapters = await store.chapters(id);
    await store.saveQuote(await store.selection(id, 0, 2));
    await store.mergeChapterWithNext(book, chapters.first);
    final after = await store.chapters(id);
    expect(after.length, 1);
    expect(after.first.end, book.units);
    expect((await store.quotes(id)).single.text, '正文');
    expect(
      (await store.chapterWindow(
        id,
        0,
        after.first,
      )).presentation.where((r) => r.image != null).length,
      1,
    );
  });
}
