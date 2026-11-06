import 'package:bandu_reader/data/schema_version.dart';

import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/core/comic_folder_worker.dart';
import 'package:bandu_reader/core/comic_source.dart';
import 'package:bandu_reader/data/book_import.dart';
import 'package:bandu_reader/data/comic_folder_import.dart';
import 'package:bandu_reader/data/comic_options.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/migration_snapshot.dart';
import 'package:bandu_reader/data/library_backup.dart';
import 'package:bandu_reader/data/library_files.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/shelf_repository.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

import 'helpers/legacy_schema.dart';

void main() {
  late Directory root, originals;
  late ReaderStore store;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('bandu-comic-library-');
    originals = await Directory(p.join(root.path, 'originals')).create();
    store = ReaderStore.forTest(NativeDatabase.memory());
  });
  tearDown(() async {
    await store.close();
    await root.delete(recursive: true);
  });
  Future<int> import() async {
    final result = await BookImportJob(
      store,
      originals,
    ).run('测试漫画.cbz', File('test/fixtures/comics/natural.cbz').openRead());
    expect(result.status, BookImportStatus.imported, reason: result.error);
    return result.bookId!;
  }

  test('schema 12 upgrade snapshots the previous library and preserves its novel position and history', () async {
    await store.close();
    final path = p.join(root.path, 'reader.sqlite');
    store = ReaderStore(File(path));
    final original = await File(p.join(originals.path, 'old.txt'))
        .writeAsString('原有小说内容');
    final id = await store.addBook('0.17 原有小说', original.path);
    await store.addBlocks(id, [const TextBlock(0, 0, '原有小说内容')]);
    await store.setState(id, 'ready');
    await store.saveReadingState(
      id,
      const ReadingState(offset: 3, fontSize: 24),
    );
    await store.recordReadingVisit(id, 'previous-version', 3);
    await store.close();
    final raw = sqlite3.open(path);
    removeFutureFixtureTables(raw, 12);
    raw.execute('PRAGMA user_version=12');
    raw.close();
    final snapshot = await snapshotBeforeUpgrade(path);
    expect(snapshot, isNotNull);
    final previous = sqlite3.open(snapshot!, mode: OpenMode.readOnly);
    try {
      expect(previous.select('PRAGMA user_version').single.values.single, 12);
      expect(
        previous.select(
          "SELECT name FROM sqlite_master WHERE name='comic_pages'",
        ),
        isEmpty,
      );
    } finally {
      previous.close();
    }
    store = ReaderStore(File(path));
    expect((await store.books()).single.title, '0.17 原有小说');
    expect((await store.readingState(id)).offset, 3);
    expect((await store.readingState(id)).fontSize, 24);
    expect((await store.readingVisits()).single.position, 3);
    expect((await store.selection(id, 0, 6)).text, '原有小说内容');
    expect(
      (await store.customSelect('PRAGMA user_version').getSingle())
          .data
          .values
          .single,
      readerSchemaVersion,
    );
    expect(await store.comicPages(id, start: 0), isEmpty);
  });
  test('cleanup refuses a linked parent and keeps outside files and its pending record', () async {
    final outside = await Directory(p.join(root.path, 'outside')).create();
    final sentinel = await File(p.join(outside.path, 'owned.png'))
        .writeAsString('keep');
    final link = p.join(originals.path, '.bandu-comic-cache');
    var created = false;
    try {
      try {
        await Link(link).create(outside.path);
        created = true;
      } on FileSystemException {
        if (!Platform.isWindows) rethrow;
        final result = await Process.run(
          'powershell.exe',
          [
            '-NoProfile',
            '-NonInteractive',
            '-Command',
            r'New-Item -ItemType Junction -Path $env:BANDU_TEST_LINK -Target $env:BANDU_TEST_TARGET -ErrorAction Stop | Out-Null',
          ],
          environment: {
            'BANDU_TEST_LINK': link,
            'BANDU_TEST_TARGET': outside.path,
          },
        );
        if (result.exitCode != 0) {
          markTestSkipped('Host does not permit a test symlink/junction');
          return;
        }
        created = true;
      }
      await store.customStatement('INSERT INTO file_cleanup VALUES(?)', [
        'originals/.bandu-comic-cache/owned.png',
      ]);
      await ShelfRepository(store, root).cleanup();
      expect(await sentinel.readAsString(), 'keep');
      expect(
        (await store
                .customSelect('SELECT count(*) n FROM file_cleanup')
                .getSingle())
            .read<int>('n'),
        1,
      );
    } finally {
      if (created) await Link(link).delete();
    }
  });

  test('comic options have platform defaults; source anchors survive reverse order and unrelated settings', () async {
    final id = await import();
    final repo = ShelfRepository(store, root);
    expect((await repo.comicReading(id, android: false)).mode, 'paged');
    expect((await repo.comicReading(id, android: true)).mode, 'scroll');
    await repo.saveComicReading(
      id,
      const ComicReadingOptions(mode: 'spread', reverse: true, rtl: true),
    );
    await repo.saveComicPosition(id, const ComicPosition(1, fraction: .625));
    final options = await repo.comicReading(id, android: true);
    expect(options.mode, 'spread');
    expect(options.rtl, true);
    expect(options.displayIndex(0, 3), 2);
    expect(options.sourceIndex(2, 3), 0);
    expect((await repo.comicPosition(id, 3)).fraction, .625);
    await store.saveReadingState(id, const ReadingState(offset: 2));
    final stale = await repo.comicPosition(id, 3);
    expect(stale.page, 2);
    expect(stale.fraction, 0);
    await expectLater(
      repo.saveComicPosition(id, const ComicPosition(3)),
      throwsArgumentError,
    );
    await expectLater(
      repo.saveComicPosition(id, const ComicPosition(0, fraction: double.nan)),
      throwsArgumentError,
    );
    await store.recordReadingVisit(id, 'comic-session', 2);
    final visits = await store.readingVisits();
    expect(visits.single.kind, 'comic');
    expect(visits.single.position, 2);
    expect((await store.readStatistics(id)).units, 0);
  });
  test('folder snapshot naturally sorts regular images without changing source bytes', () async {
    final source = await Directory(p.join(root.path, 'selected')).create();
    final first = await File('test/fixtures/comics/page1.png')
        .copy(p.join(source.path, 'page10.png'));
    await File('test/fixtures/comics/page2.png')
        .copy(p.join(source.path, 'page2.png'));
    await File(p.join(source.path, 'readme.txt')).writeAsString('ignore');
    await File(p.join(source.path, '.hidden.png')).writeAsString('ignore');
    final before = await first.readAsBytes();
    final progress = <ComicFolderProgress>[];
    final result = await ComicFolderImportJob(
      store,
      originals,
    ).run('文件夹漫画', directory: source.path, onProgress: progress.add);
    expect(result.status, BookImportStatus.imported, reason: result.error);
    final pages = await store.comicPages(result.bookId!, start: 0);
    expect(pages.map((p) => p.name), ['page2.png', 'page10.png']);
    expect(await first.readAsBytes(), before);
    expect(progress.last.files, 2);
    expect(progress.last.bytes, progress.last.totalBytes);
    expect(originals.listSync().whereType<File>().length, 1);
    expect(originals.listSync().single.path.endsWith('.cbz'), true);
  });
  test(
    'cancel during platform snapshot removes own staging and creates no book',
    () async {
      final job = ComicFolderImportJob(store, originals);
      final result = await job.run(
        'cancel',
        pack: (destination, progress) async {
          await File(destination).writeAsBytes([1, 2, 3]);
          job.cancel();
        },
      );
      expect(result.status, BookImportStatus.paused);
      expect(result.bookId, null);
      expect(originals.listSync(), isEmpty);
      expect(
        (await store.customSelect('SELECT count(*) n FROM books').getSingle())
            .read<int>('n'),
        0,
      );
    },
  );
  test(
    'no-images folder and invalid ZIP fail without usable comic indexes',
    () async {
      final source = await Directory(p.join(root.path, 'empty')).create();
      final result = await ComicFolderImportJob(
        store,
        originals,
      ).run('empty', directory: source.path);
      expect(result.status, BookImportStatus.failed);
      expect(originals.listSync(), isEmpty);
      final bad = await BookImportJob(
        store,
        originals,
      ).run('no.zip', File('test/fixtures/comics/no-images.zip').openRead());
      expect(bad.status, BookImportStatus.failed);
      expect(await store.comicPages(bad.bookId!, start: 0), isEmpty);
    },
  );
  test('portable backup retains page offsets and restores source to its new private path', () async {
    final id = await import();
    final repo = ShelfRepository(store, root);
    await repo.saveComicReading(id, const ComicReadingOptions(reverse: true));
    await repo.saveComicPosition(id, const ComicPosition(2, fraction: .25));
    final work = await Directory(p.join(root.path, 'work')).create();
    final backup = LibraryBackup(store, root, root);
    final file = await backup.create(work);
    final preview = await backup.inspect(file);
    try {
      expect(preview.metadata['schema'], readerSchemaVersion);
      expect(preview.books, 1);
      final restored = ReaderStore(
        File(p.join(preview.directory, 'reader.sqlite')),
      );
      try {
        final rows = await restored
            .customSelect('SELECT path FROM books WHERE id=$id')
            .getSingle();
        final path = rows.read<String>('path');
        expect(p.isWithin(preview.directory, path), true);
        final page = (await restored.comicPages(id, start: 2, count: 1)).single;
        final output = p.join(work.path, 'restored.png');
        await extractComicPageInWorker(path, page, output);
        expect(
          await File(output).readAsBytes(),
          await File('test/fixtures/comics/page10.png').readAsBytes(),
        );
        final config = jsonDecode(
          (await restored
                  .customSelect('SELECT config FROM reading_options')
                  .getSingle())
              .read<String>('config'),
        ) as Map;
        expect(config['comic']['reverse'], true);
        expect(config['comicAnchor']['fraction'], .25);
      } finally {
        await restored.close();
      }
    } finally {
      expect(p.isWithin(root.path, preview.directory), true);
      await Directory(preview.directory).delete(recursive: true);
    }
  });
  test('comic cache counts as cache and is purged only after source deletion commits', () async {
    final id = await import();
    final repo = ShelfRepository(store, root);
    final book = (await repo.byId(id))!.book;
    final cache = await Directory(
      p.join(
        originals.path,
        '.bandu-comic-cache',
        p.basename(book.path),
        'session-owned',
      ),
    ).create(recursive: true);
    await File(p.join(cache.path, 'page.png'))
        .writeAsBytes(List.filled(1234, 0));
    final usage = await libraryDiskUsage(root, root);
    expect(usage['图片缓存'], 1234);
    await repo.trash(id, true);
    await repo.purge(id);
    expect(await File(book.path).exists(), false);
    expect(await cache.exists(), false);
    expect(await store.comicPages(id, start: 0), isEmpty);
  });
}
