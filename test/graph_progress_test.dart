import 'dart:io';

import 'package:bandu_reader/core/pdf_text.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/pdf_options.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/reading_options.dart';
import 'package:bandu_reader/data/shelf_repository.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late ReaderStore store;
  late ShelfRepository shelf;
  setUp(() {
    store = ReaderStore.forTest(NativeDatabase.memory());
    shelf = ShelfRepository(store, Directory.systemTemp);
  });
  tearDown(() => store.close());

  Future<BookEntry> novel(String title) async {
    final id = await store.addBook(title, '/test/$title.txt');
    await store.addBlocks(id, [const TextBlock(0, 0, '甲乙丙丁戊己庚辛壬癸')]);
    await store.setState(id, 'ready');
    return (await shelf.byId(id))!.book;
  }

  test(
    'the opening viewport is saved even when the bookmark is still zero',
    () async {
      final book = await novel('甲');
      final other = await novel('乙');
      expect(await shelf.graphReadCeiling(book), 0);
      await shelf.saveEpubVisualPosition(
        book.id,
        null,
        viewport: (offset: 0, end: 4),
      );
      await shelf.saveReading(
        book.id,
        const ReadingOptions(firstLineIndent: 2),
      );
      expect(await shelf.graphReadCeiling(book), 4);
      expect(await shelf.graphReadCeiling(other), 0);
      expect((await shelf.reading(book.id)).firstLineIndent, 2);
    },
  );

  test('backtracking ignores a stale viewport and falls back to the saved bookmark', () async {
    final book = await novel('甲');
    await store.saveReadingState(book.id, const ReadingState(offset: 7));
    await shelf.saveEpubVisualPosition(
      book.id,
      null,
      viewport: (offset: 7, end: 10),
    );
    expect(await shelf.graphReadCeiling(book), 10);
    await store.saveReadingState(book.id, const ReadingState(offset: 2));
    expect(await shelf.graphReadCeiling(book), 2);
    await shelf.saveEpubVisualPosition(
      book.id,
      null,
      viewport: (offset: 2, end: 200),
    );
    expect(await shelf.graphReadCeiling(book), 2);
  });

  test('PDF uses canonical text positions in the saved page and drops a previous viewport on jump', () async {
    const path = '/test/消息.pdf';
    final id = await store.addBook('消息', path, kind: 'pdf');
    await store.preparePdfIndex(id, path, 2);
    var start = 0;
    for (var i = 0; i < 2; i++) {
      final page = PdfCanonicalPage(
        ordinal: i,
        start: start,
        text: '一二三四五六',
        width: 100,
        height: 100,
        rotation: 0,
      );
      await store.appendPdfPage(id, path, page);
      start = page.page.unitEnd;
    }
    final book = (await shelf.byId(id))!.book;
    final page = (await store.pdfPage(id, 1))!;
    expect(await shelf.graphReadCeiling(book), 0);
    await shelf.savePdfAnchor(
      id,
      const PdfPosition(1),
      visibleEnd: page.start + 2,
    );
    expect(await shelf.graphReadCeiling(book), page.start + 2);
    await shelf.savePdfPosition(id, 1);
    expect(await shelf.graphReadCeiling(book), page.start);
    await shelf.savePdfPosition(id, 0);
    expect(await shelf.graphReadCeiling(book), 0);
  });
}
