import 'dart:io';

import 'package:bandu_reader/core/ingest_worker.dart';
import 'package:bandu_reader/data/book_import.dart';
import 'package:bandu_reader/data/chapter_rules.dart';
import 'package:bandu_reader/data/library_backup.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:flutter_test/flutter_test.dart';

import 'epub_ingest_test.dart' show fixture;
import 'epub_presentation_test.dart' show pixel;

void main() {
  late Directory root;
  late ReaderStore store;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('bandu-image-only-');
    store = ReaderStore(File('${root.path}/reader.sqlite'));
  });
  tearDown(() async {
    await store.close();
    await root.delete(recursive: true);
  });
  const image =
      '<svg xmlns:xlink="http://www.w3.org/1999/xlink"><image xlink:href="../Images/cover.png"/></svg>';
  Future<BookEntry> import() async {
    final source = await fixture(
      root,
      documents: [image, image],
      assets: {'OEBPS/Images/cover.png': pixel},
    );
    final result = await BookImportJob(
      store,
      Directory('${root.path}/originals'),
    ).run('纯图片.epub', source.openRead());
    expect(result.status, BookImportStatus.imported, reason: result.error);
    return (await store.books()).single;
  }

  test('one zero-text document retains all 64 distinct image resources', () async {
    final source = await fixture(
      root,
      documents: [
        List.generate(
          64,
          (i) =>
              '<svg xmlns:xlink="http://www.w3.org/1999/xlink"><image xlink:href="../Images/image$i.png"/></svg>',
        ).join(),
      ],
      assets: {for (var i = 0; i < 64; i++) 'OEBPS/Images/image$i.png': pixel},
    );
    final result = await BookImportJob(
      store,
      Directory('${root.path}/originals'),
    ).run('64张图片.epub', source.openRead());
    expect(result.status, BookImportStatus.imported, reason: result.error);
    final book = (await store.books()).single;
    expect(book.units, 0);
    expect(book.blocks, 0);
    final window = await store.chapterWindow(
      book.id,
      0,
      (await store.chapters(book.id)).single,
    );
    final images = window.presentation.where((r) => r.image != null).toList();
    expect(images, hasLength(64));
    expect(images.map((r) => r.image).toSet(), hasLength(64));
    expect(images.every((r) => r.start == 0 && r.end == 0), true);
    expect((await store.usageTotals()).attempts, 0);
  });
  test('SVG-only EPUB imports with zero canonical blocks and document-aware image chapters', () async {
    final book = await import();
    expect(book.state, 'ready');
    expect(book.units, 0);
    expect(book.blocks, 0);
    final chapters = await store.chapters(book.id);
    expect(chapters, hasLength(2));
    for (var n = 0; n < 2; n++) {
      final w = await store.chapterWindow(book.id, 0, chapters[n]);
      expect(w.text, isEmpty);
      expect(
        w.presentation.where((r) => r.image != null).single.document,
        'OEBPS/Text/第$n.xhtml',
      );
    }
    expect(await store.customSelect('SELECT 1 FROM blocks').get(), isEmpty);
    expect((await store.usageTotals()).attempts, 0);
  });
  test('source reader without presentation capture still recognizes local SVG images', () async {
    final source = await fixture(
      root,
      documents: [image],
      assets: {'OEBPS/Images/cover.png': pixel},
    );
    final book = await store.addBook('无排版回调', source.path);
    final result = await IngestJob().run(
      source.path,
      (b) => store.addBlocks(book, b),
      (_) {},
      onChapters: (c) => store.addChapters(book, c),
    );
    expect(result.units, 0);
    expect(result.blocks, 0);
    expect((await store.chapters(book)), hasLength(1));
  });
  for (final document in [
    '',
    '<p> </p>',
    '<svg><path d="M0 0"/></svg>',
    '<svg><image href="https://example.invalid/no-network.png"/></svg>',
    '<svg><image href="../Images/missing.png"/></svg>',
    '<script><image href="../Images/cover.png"/></script>',
  ]) {
    test(
      'empty or unavailable SVG resource cannot make a book readable: $document',
      () async {
        final source = await fixture(
          root,
          documents: [document],
          assets: {'OEBPS/Images/cover.png': pixel},
        );
        final result = await BookImportJob(
          store,
          Directory('${root.path}/originals'),
        ).run('空图.epub', source.openRead());
        expect(result.status, BookImportStatus.failed);
        expect(result.error, contains('未提取到文字正文或可读取的本地图片'));
        expect((await store.usageTotals()).attempts, 0);
      },
    );
  }
  test('zero-text image position, reading visit, merge undo and portable backup preserve chapter identity', () async {
    final book = await import();
    await store.saveReadingState(
      book.id,
      const ReadingState(offset: 0, fontSize: 24, chapterOrdinal: 1),
    );
    await store.recordReadingVisit(
      book.id,
      'image-only-visit',
      0,
      chapterOrdinal: 1,
    );
    expect(
      (await store.readingVisits(bookId: book.id)).single.chapterOrdinal,
      1,
    );
    expect((await store.readStatistics(book.id)).units, 0);
    await store.mergeChapterWithNext(
      book,
      (await store.chapters(book.id)).first,
    );
    final service = LibraryBackup(store, root, root);
    final archive = await service.create(Directory('${root.path}/backup'));
    final preview = await service.inspect(archive);
    final restored = ReaderStore(File('${preview.directory}/reader.sqlite'));
    try {
      final restoredBook = (await restored.books()).single;
      expect(restoredBook.units, 0);
      expect(
        (await restored.readingVisits(bookId: book.id)).single.chapterOrdinal,
        1,
      );
      final w = await restored.chapterWindow(
        book.id,
        0,
        (await restored.chapters(book.id)).single,
      );
      expect(w.presentation.where((r) => r.image != null), hasLength(2));
      expect(await restored.undoChapterPreview(restoredBook), true);
      expect((await restored.chapters(book.id)), hasLength(2));
      expect((await restored.readStatistics(book.id)).units, 0);
    } finally {
      await restored.close();
    }
  });
}
