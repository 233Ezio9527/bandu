import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:bandu_reader/core/comic_source.dart';
import 'package:bandu_reader/core/epub_source.dart';
import 'package:bandu_reader/core/ingest_worker.dart';
import 'package:bandu_reader/core/pdf_text.dart';
import 'package:bandu_reader/core/read_scope.dart';
import 'package:bandu_reader/core/source_fingerprint.dart';
import 'package:bandu_reader/data/book_import.dart';
import 'package:bandu_reader/data/comic_options.dart';
import 'package:bandu_reader/data/content_removal_schema.dart';
import 'package:bandu_reader/data/library_backup.dart';
import 'package:bandu_reader/data/page_bookmarks.dart';
import 'package:bandu_reader/data/pdf_index_job.dart';
import 'package:bandu_reader/data/pdf_options.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/shelf_repository.dart';
import 'package:bandu_reader/data/source_cleanup.dart';
import 'package:bandu_reader/ideas/repository.dart';
import 'package:drift/drift.dart' show Variable;
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:pdfrx/pdfrx.dart';

import 'epub_ingest_test.dart' show fixture;

void main() {
  late Directory root, originals;
  late ReaderStore store;
  late List<int> png;
  setUp(() async {
    root = await Directory.systemTemp.createTemp(
      'bandu-source-cleanup-formats-',
    );
    originals = await Directory(p.join(root.path, 'originals')).create();
    store = ReaderStore(File(p.join(root.path, 'reader.sqlite')));
    png = await File('test/fixtures/epub-image-only/green.png').readAsBytes();
    await File(p.join(root.path, 'river.png')).writeAsBytes(png);
  });
  tearDown(() async {
    await store.close();
    if (root.parent.absolute.path != Directory.systemTemp.absolute.path ||
        !p.basename(root.path).startsWith('bandu-source-cleanup-formats-')) {
      throw StateError('Unexpected format cleanup fixture');
    }
    await root.delete(recursive: true);
  });

  Future<BookEntry> entry(
    ReaderStore database,
    Directory library,
    int id,
  ) async => (await ShelfRepository(database, library).byId(id))!.book;

  Future<List<String>> pdfTexts() async => List<String>.from(
    (jsonDecode(await File('test/fixtures/pdf/expected.json').readAsString())
            as Map)['textByPage']
        as List,
  );

  Future<List<int>> input(String format, bool newer) async {
    final label = newer ? '新序言' : '旧开篇';
    if (format == 'epub') {
      final file = await fixture(
        root,
        documents: [
          '<h1 id="begin">$label</h1><p>银狐在石桥边等候旅人。'
              '<a href="#note" role="doc-noteref">注释</a></p>'
              '<p><img src="../Images/river.png"/></p>'
              '<aside id="note"><h2>附注</h2><p>这是旧书自带的解释。<a href="#begin">返回</a></p></aside>',
        ],
        manifestExtra: '<item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>',
        assets: {
          'OEBPS/Images/river.png': png,
          'OEBPS/nav.xhtml': utf8.encode(
            '<html xmlns:epub="http://www.idpf.org/2007/ops"><body>'
            '<nav epub:type="toc"><ol><li><a href="Text/第0.xhtml#begin">$label</a></li>'
            '<li><a href="Text/第0.xhtml#note">附注</a></li></ol></nav></body></html>',
          ),
        },
      );
      return file.readAsBytes();
    }
    if (format == 'md') {
      return utf8.encode(
        '# $label\n\n银狐**在桥边等候**旅人。\n\n![河岸](river.png)\n\n## 第二章\n\n旅人带来地图。\n',
      );
    }
    if (format == 'cbz') {
      final archive = Archive();
      for (var page = 1; page <= (newer ? 3 : 2); page++) {
        archive.add(ArchiveFile('volume/page$page.png', png.length, png));
      }
      return ZipEncoder().encode(archive);
    }
    final pdf = await File('test/fixtures/pdf/mixed.pdf').readAsBytes();
    return newer
        ? [...pdf, ...ascii.encode('\n% synthetic second source version\n')]
        : pdf;
  }

  Future<int> import(String format, bool newer, {int? update}) async {
    if (format == 'pdf') {
      Pdfrx.cacheDirectoryPath = root.path;
      await pdfrxInitialize(tmpPath: root.path);
    }
    final result = await BookImportJob(store, originals).run(
      '格式清理.$format',
      Stream.value(await input(format, newer)),
      markdownDirectory: root,
      updateBookId: update,
    );
    expect(result.status, BookImportStatus.imported, reason: result.error);
    if (update != null) {
      expect(result.updated, true);
      expect(result.previousBookId, update);
      expect(result.versionRevision, 2);
    }
    final id = result.bookId!;
    if (format == 'pdf') {
      final book = await entry(store, root, id);
      final indexed = await PdfIndexJob(store)
          .run(id, book.path, _RecordedPdfPages(await pdfTexts()));
      expect(indexed.complete, true);
    }
    return id;
  }

  Future<void> assertPayloadAbsent(ReaderStore database, int id) async {
    for (final table in removedSourcePayloadTables) {
      expect(
        await database
            .customSelect(
              'SELECT 1 FROM $table WHERE book_id=? LIMIT 1',
              variables: [Variable(id)],
            )
            .get(),
        isEmpty,
        reason: '$table retained removed source #$id',
      );
    }
    expect(
      await database.customSelect(
        '''SELECT f.rowid FROM recall_fts f
      LEFT JOIN recall_chunks c ON c.id=f.rowid WHERE c.id IS NULL LIMIT 1''',
      ).get(),
      isEmpty,
    );
    expect(
      await database.customSelect('PRAGMA foreign_key_check').get(),
      isEmpty,
    );
  }

  for (final format in ['epub', 'md', 'cbz', 'pdf']) {
    test(
      '$format production import, derived indexes and version publication survive historical source cleanup and backup omission',
      () async {
        final old = await import(format, false);
        var oldBook = await entry(store, root, old);
        final oldIdentity = (await store.originalFingerprint(old))!;
        final notes = IdeaRepository(store);
        final point = await notes.add(old, '保留这本$format旧版的个人想法', [format]);
        String? quoteText;
        List<List<Object?>> chapters = [];
        final comic = format == 'cbz';
        final canonical = comic
            ? ''
            : (await store.selection(old, 0, oldBook.units)).text;
        if (!comic) {
          final fox = canonical.indexOf('银狐'), author = canonical.indexOf('林舟');
          final start = fox >= 0
              ? fox
              : author >= 0
              ? author
              : 0;
          final quote = await store.selection(old, start, start + 2);
          quoteText = quote.text;
          await store.saveQuote(quote);
          await store.markRead(old, [SourceRange(0, oldBook.units)]);
          await store.saveReadingState(
            old,
            ReadingState(offset: oldBook.units, fontSize: 24),
          );
          await store.ensureRecallIndex(old);
          expect(
            (await store
                    .customSelect(
                      'SELECT count(*) n FROM recall_chunks WHERE book_id=?',
                      variables: [Variable(old)],
                    )
                    .getSingle())
                .read<int>('n'),
            greaterThan(0),
          );
          if (format != 'pdf') {
            await store.ensureTextChapters(oldBook);
          }
          chapters =
              (await store
                      .customSelect(
                        'SELECT ordinal,title,start,end,path FROM chapters WHERE book_id=? ORDER BY ordinal',
                        variables: [Variable(old)],
                      )
                      .get())
                  .map((row) => row.data.values.toList())
                  .toList();
          if (format == 'epub' || format == 'md') {
            expect(chapters, isNotEmpty);
          }
        }

        if (format == 'pdf' || comic) {
          await PageBookmarkRepository(store).save(
            bookId: old,
            kind: comic ? 'comic' : 'pdf',
            anchor: comic
                ? const ComicPosition(1).toJson()
                : const PdfPosition(2).toJson(),
            label: '旧版页书签',
            note: '用户写的页附注',
          );
        }
        final cacheDirectory = p.join(
          originals.path,
          comic ? '.bandu-comic-cache' : '.bandu-epub-cache',
          p.basename(oldBook.path),
        );
        final oldComicPages = comic
            ? await store.comicPages(old, start: 0)
            : null;
        if (comic || format == 'epub') {
          await Directory(cacheDirectory).create(recursive: true);
          final image = p.join(cacheDirectory, 'page.png');
          if (comic) {
            await extractComicPageInWorker(
              oldBook.path,
              oldComicPages!.first,
              image,
            );
          } else {
            final navigation = await store.epubNavigationPage(old);
            expect(navigation, hasLength(2));
            expect(
              (await store.window(
                old,
                0,
                count: 8,
              )).presentation.any((run) => run.image != null),
              true,
            );
            await EpubSource.extractImage(
              oldBook.path,
              'OEBPS/Images/river.png',
              image,
            );
          }
          expect(await File(image).readAsBytes(), png);
        }
        if (format == 'md') {
          final window = await store.window(old, 0, count: 8);
          expect(window.presentation.any((run) => run.image != null), true);
          expect(
            (await window.markdownResources!.load('river.png')).bytes,
            png,
          );
        }
        final current = await import(format, true, update: old);
        final currentBook = await entry(store, root, current);
        final currentIdentity = (await store.originalFingerprint(current))!;
        expect(currentIdentity.fingerprint, isNot(oldIdentity.fingerprint));
        final cleanup = SourceCleanup(store, root);
        final preview = await cleanup.inspect(old);
        expect(preview.references['ideas'], 1);
        expect(preview.canonicalBytes, greaterThan(0));
        final receipt = await cleanup.commit(preview);
        expect(receipt.filesPending, false);
        oldBook = await entry(store, root, old);
        expect(await File(oldBook.path).exists(), false);
        if (comic || format == 'epub') {
          expect(await Directory(cacheDirectory).exists(), false);
        }
        await assertPayloadAbsent(store, old);
        expect((await notes.byId(point.id))!.body, point.body);
        expect((await store.bookVersion(old)).currentBookId, current);
        if (!comic) {
          await expectLater(
            store.selection(old, 0, oldBook.units),
            throwsStateError,
          );
          expect((await store.readStatistics(old)).units, oldBook.units);
          expect((await store.readingState(old)).offset, oldBook.units);
          expect((await store.readingState(old)).fontSize, 24);
          expect(
            (await store
                    .customSelect(
                      'SELECT body FROM quotes WHERE book_id=?',
                      variables: [Variable(old)],
                    )
                    .getSingle())
                .read<String>('body'),
            quoteText,
          );
          expect(
            (await store
                    .customSelect(
                      'SELECT ordinal,title,start,end,path FROM chapters WHERE book_id=? ORDER BY ordinal',
                      variables: [Variable(old)],
                    )
                    .get())
                .map((row) => row.data.values.toList())
                .toList(),
            chapters,
          );
          await expectLater(store.ensureRecallIndex(old), throwsStateError);
        }
        if (comic) {
          await expectLater(store.comicPages(old, start: 0), throwsStateError);
          await expectLater(
            store.saveComicIndex(old, oldComicPages!, path: oldBook.path),
            throwsStateError,
          );
          expect(await store.comicPages(current, start: 0), hasLength(3));
        } else if (format == 'epub') {
          await expectLater(
            store.ensureEpubPresentation(oldBook, IngestJob()),
            throwsStateError,
          );
          expect(await store.epubNavigationPage(current), hasLength(2));
          expect(
            (await store.window(current, 0, count: 8)).text,
            contains('新序言'),
          );
        } else if (format == 'md') {
          await expectLater(
            store.ensureMarkdownPresentation(oldBook, resourceRoot: root),
            throwsStateError,
          );
          expect(
            (await (await store.window(
              current,
              0,
              count: 8,
            )).markdownResources!.load('river.png')).bytes,
            png,
          );
        } else {
          await expectLater(
            PdfIndexJob(store)
                .run(old, oldBook.path, _RecordedPdfPages(await pdfTexts())),
            throwsStateError,
          );
          await expectLater(store.pdfPage(old, 0), throwsStateError);
          expect((await store.pdfPage(current, 0))!.hasText, true);
          expect((await store.pdfIndexState(current))!.complete, true);
        }
        if (format == 'pdf' || comic) {
          final bookmark = (await PageBookmarkRepository(store).list(old))
              .single;
          expect(bookmark.bookId, old);
          expect(bookmark.note, '用户写的页附注');
        }
        expect(
          await fingerprintLocalFile(File(currentBook.path)),
          currentIdentity.fingerprint,
        );

        final service = LibraryBackup(store, root, root);
        final restoredPreview = await service.inspect(
          await service.create(
            Directory(p.join(root.path, '.maintenance', 'backup-$format')),
          ),
        );
        expect((await activeLibrary(root)).path, root.path);
        final restoredRoot = Directory(restoredPreview.directory);
        final restored = ReaderStore(
          File(p.join(restoredRoot.path, 'reader.sqlite')),
        );
        try {
          expect(await restored.sourceRemoved(old), true);
          await assertPayloadAbsent(restored, old);
          expect(
            await File((await entry(restored, restoredRoot, old)).path)
                .exists(),
            false,
          );
          expect(
            (await IdeaRepository(restored).byId(point.id))!.body,
            point.body,
          );
          expect(
            (await restored.originalFingerprint(old))!.fingerprint,
            oldIdentity.fingerprint,
          );
          final restoredCurrent = await entry(restored, restoredRoot, current);
          expect(
            await fingerprintLocalFile(File(restoredCurrent.path)),
            currentIdentity.fingerprint,
          );
          if (comic) {
            expect(await restored.comicPages(current, start: 0), hasLength(3));
          } else {
            expect(
              (await restored.selection(
                current,
                0,
                restoredCurrent.units,
              )).text,
              (await store.selection(current, 0, currentBook.units)).text,
            );
            expect((await restored.readStatistics(old)).units, oldBook.units);
            expect(
              (await restored
                      .customSelect(
                        'SELECT body FROM quotes WHERE book_id=?',
                        variables: [Variable(old)],
                      )
                      .getSingle())
                  .read<String>('body'),
              quoteText,
            );
          }
          if (format == 'md') {
            expect(
              (await (await restored.window(
                current,
                0,
                count: 8,
              )).markdownResources!.load('river.png')).bytes,
              png,
            );
          }
        } finally {
          await restored.close();
        }
      },
    );
  }
}

/// Feed independently recorded fixture text through the production index job.
/// These tests verify cleanup/backup lifecycle; native PDFium extraction and
/// geometry remain covered by the separate native integration fixtures.
class _RecordedPdfPages implements PdfIndexInput {
  _RecordedPdfPages(this.pages);
  final List<String> pages;
  @override
  int get pageCount => pages.length;
  @override
  Future<PdfPageContent> load(int ordinal) async =>
      PdfPageContent(pages[ordinal], 595.276, 841.89, ordinal == 3 ? 90 : 0);
}
