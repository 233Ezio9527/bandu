import 'dart:io';

import 'package:bandu_reader/core/epub_navigation.dart';
import 'package:bandu_reader/core/epub_source.dart';
import 'package:bandu_reader/core/epub_presentation.dart';
import 'package:bandu_reader/data/book_import.dart';
import 'package:bandu_reader/data/chapter_rules.dart';
import 'package:bandu_reader/data/library_backup.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/schema_version.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart' as sql;

import 'epub_ingest_test.dart' show fixture;
import 'epub_presentation_test.dart' show pixel;
import 'helpers/legacy_schema.dart';

void main() {
  late Directory root;
  late ReaderStore store;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('bandu-epub-members-');
    store = ReaderStore(File('${root.path}/reader.sqlite'));
  });
  tearDown(() async {
    await store.close();
    await root.delete(recursive: true);
  });
  const image =
      '<svg xmlns:xlink="http://www.w3.org/1999/xlink"><image xlink:href="../Images/cover.png"/></svg>';
  String document(int n) => 'OEBPS/Text/第$n.xhtml';
  Future<BookEntry> import(List<String> docs) async {
    final source = await fixture(
      root,
      documents: docs,
      assets: {'OEBPS/Images/cover.png': pixel},
    );
    final imported = await BookImportJob(
      store,
      Directory('${root.path}/originals'),
    ).run('成员.epub', source.openRead());
    expect(imported.status, BookImportStatus.imported, reason: imported.error);
    return (await store.books()).single;
  }

  Future<List<String>> images(BookEntry book, int ordinal) async {
    final chapter = (await store.chapters(book.id))
        .firstWhere((c) => c.ordinal == ordinal);
    return (await store.chapterWindow(book.id, 0, chapter)).presentation
        .where((r) => r.image != null)
        .map((r) => r.document!)
        .toList();
  }

  Future<List<List<Object?>>> members() async =>
      (await store
              .customSelect(
                'SELECT chapter_ordinal,document FROM epub_chapter_documents ORDER BY chapter_ordinal,document',
              )
              .get())
          .map(
            (r) => [r.read<int>('chapter_ordinal'), r.read<String>('document')],
          )
          .toList();

  test('same-coordinate images merge and undo without mixing the following document', () async {
    final book = await import([image, image, '<p>银狐过桥。</p>']);
    final text = (await store.selection(book.id, 0, book.units)).text;
    await store.saveQuote(await store.selection(book.id, 0, 2));
    expect(await images(book, 0), [document(0)]);
    expect(await images(book, 1), [document(1)]);
    await store.mergeChapterWithNext(
      book,
      (await store.chapters(book.id)).first,
    );
    expect(await images(book, 0), [document(0), document(1)]);
    expect(await images(book, 1), isEmpty);
    for (final n in [0, 1]) {
      final target = EpubTarget(document(n));
      final offset = (await store.resolveEpubTarget(book.id, target))!;
      expect((await store.epubChapterAt(book.id, target, offset))!.ordinal, 0);
    }
    expect(await store.undoChapterPreview(book), true);
    expect(await images(book, 0), [document(0)]);
    expect(await images(book, 1), [document(1)]);
    expect((await store.selection(book.id, 0, book.units)).text, text);
    expect((await store.quotes(book.id)).single.text, text.substring(0, 2));
    expect((await store.usageTotals()).attempts, 0);
  });

  test('trailing image, blank document and text merge retain end-boundary ownership', () async {
    final book = await import([
      '<p id="start">正文。<a href="第2.xhtml">封底</a></p>',
      '',
      image,
    ]);
    final chapters = await store.chapters(book.id);
    expect(chapters.last.start, book.units);
    await store.mergeChapterWithNext(book, chapters[1]);
    expect(await images(book, 1), [document(2)]);
    await store.mergeChapterWithNext(
      book,
      (await store.chapters(book.id)).first,
    );
    expect(await images(book, 0), [document(2)]);
    final chapter = (await store.chapters(book.id)).single;
    final window = await store.chapterWindow(book.id, 0, chapter);
    expect(window.links, hasLength(1));
    expect(
      (await store.epubChapterAt(
        book.id,
        EpubTarget(document(2)),
        book.units,
      ))!.ordinal,
      0,
    );
    expect(await store.undoChapterPreview(book), true);
    expect(await images(book, 0), isEmpty);
    expect(await images(book, 1), [document(2)]);
  });

  test(
    'merged documents split into their own members and keep both link sources',
    () async {
      final book = await import([
        '<p id="a"><a href="第1.xhtml#b">前文</a>甲乙丙。</p>',
        '$image<p id="b"><a href="第0.xhtml#a">后文</a>丁戊己。</p>',
        image,
      ]);
      final boundary = (await store.chapters(book.id))[1].start;
      await store.mergeChapterWithNext(
        book,
        (await store.chapters(book.id)).first,
      );
      final merged = (await store.chapters(book.id)).first;
      expect(
        (await store.chapterWindow(book.id, 0, merged)).links,
        hasLength(2),
      );
      await store.splitChapter(book, merged, boundary, '重新拆分');
      expect(await members(), [
        [0, document(0)],
        [1, document(1)],
        [2, document(2)],
      ]);
      expect(await images(book, 0), isEmpty);
      expect(await images(book, 1), [document(1)]);
      expect(await images(book, 2), [document(2)]);
      for (final n in [0, 1]) {
        final c = (await store.chapters(book.id))[n];
        final w = await store.chapterWindow(book.id, 0, c);
        expect(w.links, hasLength(1));
        expect(
          w.links.single.documentId,
          await store.epubDocumentId(book.id, document(n)),
        );
      }
      expect(await store.undoChapterPreview(book), true);
      expect(await images(book, 0), [document(1)]);
      expect((await store.chapters(book.id)), hasLength(2));
    },
  );

  test('splitting at a document boundary keeps the preceding trailing image in its document', () async {
    final book = await import(['<p>第一文档。</p>$image', '$image<p>第二文档。</p>']);
    final boundary = (await store.chapters(book.id))[1].start;
    await store.mergeChapterWithNext(
      book,
      (await store.chapters(book.id)).first,
    );
    await store.splitChapter(
      book,
      (await store.chapters(book.id)).single,
      boundary,
      '文档二',
    );
    expect(await images(book, 0), [document(0)]);
    expect(await images(book, 1), [document(1)]);
  });

  test('an image at a split inside one document appears once in the following half', () async {
    final book = await import(['<p>前半。</p>$image<p>后半。</p>']);
    final runs = (await store.window(book.id, 0)).presentation;
    final boundary = runs.singleWhere((r) => r.image != null).start;
    await store.splitChapter(
      book,
      (await store.chapters(book.id)).single,
      boundary,
      '后半',
    );
    expect(await images(book, 0), isEmpty);
    expect(await images(book, 1), [document(0)]);
  });

  test('storage-level zero-length image chapters merge and undo without adding canonical markers', () async {
    final id = await store.addBook('存储层零长度图页', '/owned-zero.epub');
    await store.addPresentation(id, [
      EpubRun(0, 0, const EpubStyle(), image: 'a.png', document: document(0)),
      EpubRun(0, 0, const EpubStyle(), image: 'b.png', document: document(1)),
    ]);
    await store.addChapters(id, [
      ChapterEntry('图页一', document(0), 0, 0),
      ChapterEntry('图页二', document(1), 0, 0),
    ]);
    await store.finishPresentation(id);
    await store.setState(id, 'ready');
    final book = (await store.books()).single;
    expect(book.units, 0);
    await store.mergeChapterWithNext(
      book,
      (await store.chapters(book.id)).first,
    );
    expect(await images(book, 0), [document(0), document(1)]);
    expect(await store.undoChapterPreview(book), true);
    expect(await images(book, 0), [document(0)]);
    expect(await images(book, 1), [document(1)]);
  });

  test(
    'merging earlier zero-text chapters shifts a later selected image ordinal',
    () async {
      final book = await import([image, image, image, '<p>正文。</p>']);
      await store.saveReadingState(
        book.id,
        const ReadingState(offset: 0, chapterOrdinal: 2),
      );
      await store.mergeChapterWithNext(
        book,
        (await store.chapters(book.id)).first,
      );
      expect((await store.readingState(book.id)).offset, 0);
      expect((await store.readingState(book.id)).chapterOrdinal, 1);
      expect(await images(book, 1), [document(2)]);
    },
  );

  test(
    'a chapter does not load hundreds of unrelated images sharing its offset',
    () async {
      final book = await import([image, image, '<p>正文。</p>']);
      await store.addPresentation(book.id, [
        for (var n = 0; n < 1200; n++)
          EpubRun(
            0,
            0,
            const EpubStyle(),
            image: 'unrelated$n.png',
            document: 'unrelated$n.xhtml',
          ),
      ]);
      expect(await images(book, 0), [document(0)]);
      expect(await images(book, 1), [document(1)]);
      final last = (await store.chapters(book.id)).last;
      final w = await store.chapterWindow(book.id, 0, last);
      expect(w.presentation.where((r) => r.image != null), isEmpty);
      expect(w.presentation.length, lessThan(10));
    },
  );

  test(
    'schema26 merged text and undo recover all overlapping documents',
    () async {
      final book = await import(['<p>第一文档。</p>', '$image<p>第二文档。</p>']);
      await store.mergeChapterWithNext(
        book,
        (await store.chapters(book.id)).first,
      );
      await store.renameChapter(
        book,
        (await store.chapters(book.id)).single,
        '合并旧版',
      );
      await store.close();
      final db = sql.sqlite3.open('${root.path}/reader.sqlite');
      removeFutureFixtureTables(db, 26);
      db.execute('PRAGMA user_version=26');
      db.close();
      store = ReaderStore(File('${root.path}/reader.sqlite'));
      expect(
        (await store.customSelect('PRAGMA user_version').getSingle())
            .data
            .values
            .single,
        readerSchemaVersion,
      );
      expect(await members(), [
        [0, document(0)],
        [0, document(1)],
      ]);
      expect(await images(book, 0), [document(1)]);
      expect(await store.undoChapterPreview(book), true);
      expect(await images(book, 0), [document(1)]);
      expect(
        (await store.customSelect('PRAGMA foreign_key_check').get()),
        isEmpty,
      );
    },
  );

  test(
    'full backup preserves merged zero-text chapters and their undo membership',
    () async {
      final book = await import([image, image, '<p>正文。</p>']);
      await store.mergeChapterWithNext(
        book,
        (await store.chapters(book.id)).first,
      );
      final service = LibraryBackup(
        store,
        root,
        Directory('${root.path}/support'),
      );
      final archive = await service.create(Directory('${root.path}/backups'));
      final preview = await service.inspect(archive);
      final restored = ReaderStore(File('${preview.directory}/reader.sqlite'));
      try {
        final c = (await restored.chapters(book.id)).first;
        expect(
          (await restored.chapterWindow(
            book.id,
            0,
            c,
          )).presentation.where((r) => r.image != null),
          hasLength(2),
        );
        final restoredBook = (await restored.books()).single;
        expect(await restored.undoChapterPreview(restoredBook), true);
        expect((await restored.chapters(book.id)), hasLength(3));
      } finally {
        await restored.close();
      }
    },
  );

  test(
    'invalid and orphan member rows are rejected before creating an archive',
    () async {
      final book = await import([image, '<p>正文。</p>']);
      final service = LibraryBackup(
        store,
        root,
        Directory('${root.path}/support'),
      );
      var attempt = 0;
      for (final value in [
        '../outside.xhtml',
        '/absolute.xhtml',
        'C:unsafe',
        'bad\\path',
        'a/../b',
      ]) {
        await store.customStatement(
          'INSERT INTO epub_chapter_documents VALUES(?,?,?)',
          [book.id, 0, value],
        );
        await expectLater(
          service.create(Directory('${root.path}/bad-backups-${attempt++}')),
          throwsFormatException,
        );
        await store.customStatement(
          'DELETE FROM epub_chapter_documents WHERE document=?',
          [value],
        );
      }
      await store.customStatement(
        'INSERT INTO epub_chapter_documents VALUES(?,?,?)',
        [book.id, -1, document(0)],
      );
      await expectLater(
        service.create(Directory('${root.path}/bad-backups-${attempt++}')),
        throwsFormatException,
      );
    },
  );
}
