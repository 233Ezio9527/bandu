import 'package:bandu_reader/data/schema_version.dart';

import 'dart:io';

import 'package:bandu_reader/data/book_import.dart';
import 'package:bandu_reader/data/comic_options.dart';
import 'package:bandu_reader/data/library_backup.dart';
import 'package:bandu_reader/data/migration_snapshot.dart';
import 'package:bandu_reader/data/page_bookmarks.dart';
import 'package:bandu_reader/data/pdf_options.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/shelf_repository.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

import 'helpers/legacy_schema.dart';

void main() {
  late Directory root, originals;
  late ReaderStore store;
  late PageBookmarkRepository repo;
  late int pdf;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('bandu-page-marks-');
    originals = await Directory(p.join(root.path, 'originals')).create();
    store = ReaderStore(File(p.join(root.path, 'reader.sqlite')));
    repo = PageBookmarkRepository(store);
    final source = await File('test/fixtures/pdf/mixed.pdf')
        .copy(p.join(originals.path, 'source.pdf'));
    pdf = await store.addBook('PDF 页书签', source.path, kind: 'pdf');
    await store.preparePdfIndex(pdf, source.path, 100);
  });
  tearDown(() async {
    await store.close();
    await root.delete(recursive: true);
  });

  test('page bookmarks retain scanned-page anchors, edit in place, paginate and isolate books', () async {
    for (var page = 0; page < 45; page++) {
      await repo.save(
        bookId: pdf,
        kind: 'pdf',
        anchor: PdfPosition(page, fraction: .3, zoomRatio: 1.5).toJson(),
        label: '页 $page',
      );
    }
    final first = await repo.list(pdf),
        second = await repo.list(pdf, offset: 20),
        last = await repo.list(pdf, offset: 40);
    expect(first.length, 20);
    expect(second.length, 20);
    expect(last.length, 5);
    expect(second.first.page, 20);
    expect(last.last.page, 44);
    final before = (await repo.atPage(pdf, 4))!;
    final sameId = await repo.save(
      bookId: pdf,
      kind: 'pdf',
      anchor: before.anchor,
      label: '扫描页',
      note: '我的附注',
    );
    expect(sameId, before.id);
    final edited = (await repo.atPage(pdf, 4))!;
    expect(edited.note, '我的附注');
    expect(edited.pdfPosition.zoomRatio, 1.5);
    final other = await store.addBook('另一本', 'other.pdf', kind: 'pdf');
    expect(await repo.list(other), isEmpty);
    await repo.delete(other, before.id);
    expect(await repo.atPage(pdf, 4), isNotNull);
    await repo.delete(pdf, before.id);
    expect(await repo.atPage(pdf, 4), isNull);
    expect((await store.readStatistics(pdf)).units, 0);
    expect((await store.pdfIndexState(pdf))!.indexed, 0);
  });

  test('bookmarks validate source kind, known page count, lengths and finite coordinates', () async {
    await expectLater(
      repo.save(
        bookId: pdf,
        kind: 'pdf',
        anchor: const PdfPosition(100).toJson(),
      ),
      throwsArgumentError,
    );
    await expectLater(
      repo.save(
        bookId: pdf,
        kind: 'comic',
        anchor: const ComicPosition(0).toJson(),
      ),
      throwsArgumentError,
    );
    await expectLater(
      repo.save(
        bookId: pdf,
        kind: 'pdf',
        anchor: const PdfPosition(0, fraction: double.nan).toJson(),
      ),
      throwsArgumentError,
    );
    await expectLater(
      repo.save(
        bookId: pdf,
        kind: 'pdf',
        anchor: const PdfPosition(0).toJson(),
        label: 'x' * 121,
      ),
      throwsArgumentError,
    );
    await expectLater(repo.list(pdf, limit: 101), throwsArgumentError);
    final text = await store.addBook('小说', 'text.txt');
    await expectLater(
      repo.save(
        bookId: text,
        kind: 'pdf',
        anchor: const PdfPosition(0).toJson(),
      ),
      throwsArgumentError,
    );
  });

  test('comic page coordinates remain in source order and survive complete backup with PDF anchors', () async {
    final imported = await BookImportJob(
      store,
      originals,
    ).run('漫画.cbz', File('test/fixtures/comics/natural.cbz').openRead());
    expect(imported.status, BookImportStatus.imported);
    final comic = imported.bookId!;
    await repo.save(
      bookId: comic,
      kind: 'comic',
      anchor: const ComicPosition(1, fraction: .6).toJson(),
      label: '反向阅读也还是原页',
    );
    await repo.save(
      bookId: pdf,
      kind: 'pdf',
      anchor: const PdfPosition(
        4,
        fraction: -.03,
        xFraction: -.1,
        zoomRatio: .8,
      ).toJson(),
      note: '扫描页',
    );
    final shelf = ShelfRepository(store, root);
    await shelf.savePdfReading(
      pdf,
      const PdfReadingOptions(mode: 'paged', fit: 'page'),
    );
    final backup = LibraryBackup(store, root, root);
    final archive = await backup.create(Directory(p.join(root.path, 'work')));
    final preview = await backup.inspect(archive);
    expect(preview.metadata['schema'], readerSchemaVersion);
    final restored = ReaderStore(
      File(p.join(preview.directory, 'reader.sqlite')),
    );
    try {
      final marks = PageBookmarkRepository(restored);
      expect((await marks.list(comic)).single.comicPosition.fraction, .6);
      expect((await marks.list(pdf)).single.pdfPosition.xFraction, -.1);
      expect((await marks.list(pdf)).single.note, '扫描页');
      expect(
        await ShelfRepository(
          restored,
          Directory(preview.directory),
        ).pdfReading(pdf),
        const PdfReadingOptions(mode: 'paged', fit: 'page'),
      );
      expect(
        await restored.customSelect('PRAGMA foreign_key_check').get(),
        isEmpty,
      );
    } finally {
      await restored.close();
    }
    await shelf.trash(comic, true);
    expect((await repo.list(comic)).length, 1);
    await shelf.purge(comic);
    expect(await repo.list(comic), isEmpty);
    expect((await repo.list(pdf)).length, 1);
  });

  test('schema 14 upgrade snapshots original and adds page bookmarks without changing PDF coordinates', () async {
    final path = p.join(root.path, 'reader.sqlite');
    final shelf = ShelfRepository(store, root);
    await shelf.savePdfPosition(pdf, 4);
    await store.close();
    final previous = sqlite3.open(path);
    removeFutureFixtureTables(previous, 14);
    previous.execute('PRAGMA user_version=14');
    previous.close();
    final snapshot = await snapshotBeforeUpgrade(path);
    expect(snapshot, isNotNull);
    final raw = sqlite3.open(snapshot!, mode: OpenMode.readOnly);
    expect(raw.select('PRAGMA user_version').single.values.single, 14);
    expect(
      raw.select("SELECT name FROM sqlite_master WHERE name='page_bookmarks'"),
      isEmpty,
    );
    raw.close();
    store = ReaderStore(File(path));
    repo = PageBookmarkRepository(store);
    expect((await ShelfRepository(store, root).pdfAnchor(pdf)).page, 4);
    await repo.save(
      bookId: pdf,
      kind: 'pdf',
      anchor: const PdfPosition(4).toJson(),
    );
    expect((await repo.list(pdf)).single.page, 4);
    expect((await store.pdfIndexState(pdf))!.indexed, 0);
    expect((await store.readStatistics(pdf)).units, 0);
  });
}
