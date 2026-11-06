import 'package:bandu_reader/data/schema_version.dart';

import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart' show Variable;
import 'package:bandu_reader/core/epub_navigation.dart';
import 'package:bandu_reader/core/ingest_worker.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/book_import.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/library_backup.dart';
import 'package:bandu_reader/data/shelf_repository.dart';
import 'package:sqlite3/sqlite3.dart' as sql;
import 'package:flutter_test/flutter_test.dart';

import 'epub_ingest_test.dart' show fixture;
import 'helpers/legacy_schema.dart';

void main() {
  late Directory root;
  late ReaderStore store;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('bandu-nav-store-');
    store = ReaderStore(File('${root.path}/library.sqlite'));
  });
  tearDown(() async {
    await store.close();
    await root.delete(recursive: true);
  });
  Future<File> publication() => fixture(
    root,
    documents: [
      '<h1 id="title">开端</h1><p id="fox">银狐<a href="#note" role="doc-noteref">1</a>过桥。</p><p id="note">本地注释。<a href="#fox">返回</a></p>',
    ],
    manifestExtra: '<item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>',
    assets: {
      'OEBPS/nav.xhtml': utf8.encode(
        '<html xmlns:epub="http://www.idpf.org/2007/ops"><body><nav epub:type="toc"><ol><li><span>第一部分</span><ol><li><a href="Text/第0.xhtml#fox">银狐</a></li><li><a href="Text/第0.xhtml#missing">失效位置</a></li></ol></li></ol></nav></body></html>',
      ),
    },
  );

  test('schema 20 upgrade and backup preserve manually renamed chapters and new navigation', () async {
    final source = await publication();
    final imported = await BookImportJob(
      store,
      Directory('${root.path}/managed/originals'),
    ).run('旧版.epub', source.openRead());
    final id = imported.bookId!, text = (await store.window(id, 0)).text;
    await store.customStatement(
      "UPDATE chapters SET title='用户自定标题' WHERE book_id=?",
      [id],
    );
    await store.saveQuote((await store.window(id, 0)).select(0, 2));
    await store.close();
    final old = sql.sqlite3.open('${root.path}/library.sqlite');
    removeFutureFixtureTables(old, 20);
    old.execute('PRAGMA user_version=20');
    old.close();
    store = ReaderStore(File('${root.path}/library.sqlite'));
    expect(
      (await store.customSelect('PRAGMA user_version').getSingle())
          .data
          .values
          .single,
      readerSchemaVersion,
    );
    expect(await store.hasEpubNavigation(id), false);
    await store.ensureEpubPresentation(
      (await store.books()).single,
      IngestJob(),
    );
    expect((await store.chapters(id)).single.title, '用户自定标题');
    expect((await store.window(id, 0)).text, text);
    expect((await store.quotes(id)).single.text, '开端');
    final service = LibraryBackup(
      store,
      Directory('${root.path}/managed'),
      root,
    );
    final archive = await service.create(Directory('${root.path}/backup'));
    final preview = await service.inspect(archive);
    expect(preview.metadata['schema'], readerSchemaVersion);
    final restored = ReaderStore(File('${preview.directory}/reader.sqlite'));
    try {
      expect(
        (await restored.epubNavigationPage(id)).map((n) => n.entry.title),
        ['第一部分', '银狐', '失效位置'],
      );
      expect(
        await restored.resolveEpubTarget(
          id,
          const EpubTarget('OEBPS/Text/第0.xhtml', 'fox'),
        ),
        text.indexOf('银狐'),
      );
      expect((await restored.chapters(id)).single.title, '用户自定标题');
      expect(
        await restored.customSelect('PRAGMA foreign_key_check').get(),
        isEmpty,
      );
    } finally {
      await restored.close();
    }
  });

  test('real import saves hierarchical navigation, resolves exact IDs and preserves canonical positions', () async {
    final source = await publication();
    final result = await BookImportJob(
      store,
      Directory('${root.path}/managed'),
    ).run('导航.epub', source.openRead());
    expect(result.status, BookImportStatus.imported);
    final id = result.bookId!, before = await store.window(id, 0);
    expect(await store.hasEpubNavigation(id), true);
    final toc = await store.epubNavigationPage(id);
    expect(toc.map((n) => n.entry.title), ['第一部分', '银狐', '失效位置']);
    expect(toc.map((n) => n.entry.parent), [null, 0, 0]);
    expect(toc.first.hasChildren, true);
    expect(toc[1].offset, before.text.indexOf('银狐'));
    expect(toc.last.offset, isNull);
    final spans = await store.epubLinkSpans(id, 0, before.text.length);
    expect(spans, hasLength(2));
    final link = (await store.loadEpubLink(id, spans.first))!;
    expect(before.text.substring(link.start, link.end), '1');
    expect(
      await store.resolveEpubTarget(id, link.target),
      before.text.indexOf('本地注释'),
    );
    expect(
      await store.resolveEpubTarget(
        id,
        const EpubTarget('OEBPS/Text/第0.xhtml', 'missing'),
      ),
      isNull,
    );
    final quote = before.select(0, 2);
    await store.saveQuote(quote);
    await store.saveReadingState(
      id,
      const ReadingState(offset: 7, fontSize: 24),
    );
    await store.ensureEpubPresentation(
      (await store.books()).single,
      IngestJob(),
    );
    expect((await store.window(id, 0)).text, before.text);
    expect((await store.quotes(id)).single.text, quote.text);
    expect((await store.readingState(id)).offset, 7);
    expect((await store.readStatistics(id)).units, 0);
  });

  test('style-ready old EPUB gains navigation without rewriting blocks, quotes or read holes', () async {
    final file = await publication(),
        id = await store.addBook('旧书', '${root.path}/fixture.epub');
    await IngestJob().run(
      file.path,
      (b) => store.addBlocks(id, b),
      (_) {},
      onPresentation: (r) => store.addPresentation(id, r),
    );
    await store.finishPresentation(id);
    final before = await store.window(id, 0);
    await store.saveQuote(before.select(0, 2));
    await store.ensureEpubPresentation(
      (await store.books()).single,
      IngestJob(),
    );
    expect(await store.hasEpubNavigation(id), true);
    expect((await store.window(id, 0)).text, before.text);
    expect((await store.quotes(id)).single.text, '开端');
    expect((await store.readStatistics(id)).units, 0);
  });

  test(
    'paged navigation, duplicate IDs, cross-book isolation and cascades',
    () async {
      final id = await store.addBook('大目录', '/synthetic.epub'),
          other = await store.addBook('其他书', '/other.epub');
      await store.addBlocks(id, [TextBlock(0, 0, '字' * 500)]);
      await store.addBlocks(other, [const TextBlock(0, 0, '别书')]);
      await store.addEpubAnchors(id, [
        const EpubAnchor(EpubTarget('a.xhtml', 'same'), 2),
        const EpubAnchor(EpubTarget('a.xhtml', 'same'), 8),
      ]);
      expect(
        await store.resolveEpubTarget(id, const EpubTarget('a.xhtml', 'same')),
        2,
      );
      expect(
        await store.resolveEpubTarget(
          other,
          const EpubTarget('a.xhtml', 'same'),
        ),
        isNull,
      );
      final entries = List.generate(
        250,
        (i) => EpubNavEntry(i, null, 0, '目录 $i', EpubTarget('chapter$i.xhtml')),
      );
      await store.finishEpubNavigation(id, entries, '');
      final a = await store.epubNavigationPage(id),
          b = await store.epubNavigationPage(id, after: 99),
          c = await store.epubNavigationPage(id, after: 199);
      expect([a.length, b.length, c.length], [100, 100, 50]);
      expect(c.last.entry.ordinal, 249);
      await expectLater(
        store.addEpubAnchors(id, [
          const EpubAnchor(EpubTarget('../escape'), 0),
        ]),
        throwsArgumentError,
      );
      await expectLater(
        store.finishEpubNavigation(id, [
          const EpubNavEntry(0, 0, 1, '坏层级', null),
        ], ''),
        throwsArgumentError,
      );
      expect((await store.epubNavigationPage(id)).length, 100);
      // Raw source-row deletion bypasses dependent text/index/config tables.
      // The repository purge must remove the complete owned graph atomically.
      await expectLater(
        store.customStatement('DELETE FROM books WHERE id=?', [id]),
        throwsA(
          isA<Object>().having(
            (error) => error.toString(),
            'remote SQLite constraint error',
            allOf(
              contains('SqliteException(787)'),
              contains('FOREIGN KEY constraint failed'),
            ),
          ),
        ),
      );
      expect((await store.epubNavigationPage(id)).length, 100);
      expect((await store.window(id, 0)).text, '字' * 500);
      final shelf = ShelfRepository(store, root);
      await shelf.trash(id, true);
      await shelf.purge(id);
      expect(await store.epubNavigationPage(id), isEmpty);
      expect(
        (await store
                .customSelect(
                  'SELECT COUNT(*) n FROM epub_documents WHERE book_id=?',
                  variables: [Variable(id)],
                )
                .getSingle())
            .read<int>('n'),
        0,
      );
      expect((await store.books()).single.id, other);
      expect((await store.window(other, 0)).text, '别书');
      expect(
        await store.customSelect('PRAGMA foreign_key_check').get(),
        isEmpty,
      );
    },
  );
}
