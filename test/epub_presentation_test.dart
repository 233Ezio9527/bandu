import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/core/epub_presentation.dart';
import 'package:bandu_reader/core/epub_source.dart';
import 'package:bandu_reader/core/ingest_worker.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:flutter_test/flutter_test.dart';

import 'epub_ingest_test.dart' as fixture;

final pixel = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+a9XcAAAAASUVORK5CYII=',
);

void main() {
  late Directory temp;
  late ReaderStore store;
  setUp(() async {
    temp = await Directory.systemTemp.createTemp('bandu-epub-style-');
    store = ReaderStore(File('${temp.path}/reader.sqlite'));
  });
  tearDown(() async {
    await store.close();
    await temp.delete(recursive: true);
  });

  Future<File> book() => fixture.fixture(
    temp,
    head: '<link rel="stylesheet" href="../Styles/book.css"/><style>h1 {font-size:1.8em}</style>',
    assets: {
      'OEBPS/Styles/book.css': utf8.encode(
        'h1.title {font-size:170%;text-align:center} p {text-indent:2em} .small {font-size:80%} strong {color:#b35c31}',
      ),
      'OEBPS/Images/cover.png': pixel,
    },
    documents: [
      '<svg xmlns:xlink="http://www.w3.org/1999/xlink"><image xlink:href="../Images/cover.png"/></svg>',
      '<p><img src="../Images/cover.png"/></p><h1 class="title">章节标题</h1><p>同样的文字<strong>强调</strong><span class="small">小字</span>。</p>',
    ],
  );

  test('linked and embedded CSS, SVG image wrapper and img overlay preserve old canonical text', () async {
    final file = await book();
    final old = await EpubSource(file.path).read().join();
    final runs = <EpubRun>[];
    final id = await store.addBook('图文书', file.path);
    await IngestJob().run(
      file.path,
      (b) => store.addBlocks(id, b),
      (_) {},
      onPresentation: (batch) async {
        expect(batch.length, lessThanOrEqualTo(256));
        runs.addAll(batch);
        await store.addPresentation(id, batch);
      },
    );
    await store.finishPresentation(id);
    final w = await store.window(id, 0);
    expect(w.text, old);
    expect(old, '[图片]\n\n章节标题\n\n同样的文字强调小字。\n\n');
    final images = runs.where((r) => r.image != null).toList();
    expect(images.length, 2);
    expect(images.first.start, images.first.end); // formerly omitted SVG cover
    expect(images.last.end - images.last.start, 4);
    final title = runs.firstWhere(
      (r) => r.start <= old.indexOf('章节') && r.end > old.indexOf('章节'),
    );
    expect(title.style.scale, 1.7); // specificity wins over later tag selector
    expect(title.style.bold, true);
    expect(title.style.align, 'center');
    final small = runs.firstWhere(
      (r) => r.start <= old.indexOf('小字') && r.end > old.indexOf('小字'),
    );
    expect(small.style.scale, .8);
    expect(small.style.indent, 2);
    expect(w.presentation.where((r) => r.image != null).length, 2);
    final target = '${temp.path}/image-cache/cover.png';
    await EpubSource.extractImage(file.path, images.first.image!, target);
    expect(await File(target).readAsBytes(), pixel);
    await expectLater(
      EpubSource.extractImage(file.path, '../outside.png', target),
      throwsFormatException,
    );
    await expectLater(
      EpubSource.extractImage(file.path, 'https://remote/image.png', target),
      throwsFormatException,
    );
  });

  test(
    'existing EPUB gains formatting once, with quotes and positions unchanged',
    () async {
      final file = await book();
      final id = await store.addBook('旧 EPUB', file.path);
      await IngestJob().run(file.path, (b) => store.addBlocks(id, b), (_) {});
      final before = await store.window(id, 0);
      final quote = before.select(6, 10);
      await store.saveQuote(quote);
      await store.saveReadingState(
        id,
        const ReadingState(offset: 12, fontSize: 24),
      );
      final entry = (await store.books()).single;
      await store.ensureEpubPresentation(entry, IngestJob());
      final after = await store.window(id, 0);
      expect(after.text, before.text);
      expect(after.epubPath, file.path);
      expect(after.presentation, isNotEmpty);
      expect((await store.quotes(id)).single.text, quote.text);
      expect((await store.readingState(id)).offset, 12);
      expect((await store.readingState(id)).fontSize, 24);
      final count = after.presentation.length;
      await store.ensureEpubPresentation(entry, IngestJob());
      expect((await store.window(id, 0)).presentation.length, count);
    },
  );

  test('mismatched source rolls back overlay, never overwrites canonical text or quotes', () async {
    final file = await book();
    final id = await store.addBook('不一致', file.path);
    await IngestJob().run(file.path, (b) => store.addBlocks(id, b), (_) {});
    final before = (await store.window(id, 0)).text;
    final q = await store.selection(id, 6, 10);
    await store.saveQuote(q);
    await fixture.fixture(temp, documents: ['<p>不同的正文</p>']);
    await expectLater(
      store.ensureEpubPresentation((await store.books()).single, IngestJob()),
      throwsStateError,
    );
    final after = await store.window(id, 0);
    expect(after.text, before);
    expect(after.epubPath, isNull);
    expect((await store.quotes(id)).single.text, q.text);
    expect(
      (await store
              .customSelect('SELECT COUNT(*) AS n FROM epub_runs')
              .getSingle())
          .read<int>('n'),
      0,
    );
  });

  test(
    'distinct zero-text SVG chapters only display their own image',
    () async {
      final file = await fixture.fixture(
        temp,
        documents: [
          '<svg xmlns:xlink="http://www.w3.org/1999/xlink"><image xlink:href="../Images/a.png"/></svg>',
          '<svg xmlns:xlink="http://www.w3.org/1999/xlink"><image xlink:href="../Images/b.png"/></svg>',
          '<h1>正文</h1><p>文字。</p>',
        ],
        assets: {'OEBPS/Images/a.png': pixel, 'OEBPS/Images/b.png': pixel},
      );
      final id = await store.addBook('双封面', file.path);
      await IngestJob().run(
        file.path,
        (b) => store.addBlocks(id, b),
        (_) {},
        onChapters: (c) => store.addChapters(id, c),
        onPresentation: (r) => store.addPresentation(id, r),
      );
      await store.finishPresentation(id);
      final chapters = await store.chapters(id);
      final first = await store.chapterWindow(id, 0, chapters[0]);
      final second = await store.chapterWindow(id, 0, chapters[1]);
      expect(first.text, isEmpty);
      expect(second.text, isEmpty);
      expect(first.presentation.single.image, 'OEBPS/Images/a.png');
      expect(second.presentation.single.image, 'OEBPS/Images/b.png');
    },
  );

  test('dense formatting streams bounded metadata batches with exact canonical source', () async {
    final body = List.generate(
      3000,
      (i) => '<p>段落$i <strong>强调</strong>尾声。</p>',
    ).join();
    final file = await fixture.fixture(temp, documents: [body]);
    final canonical = await EpubSource(file.path).read().join();
    final id = await store.addBook('密集排版', file.path);
    var calls = 0;
    await IngestJob().run(
      file.path,
      (b) => store.addBlocks(id, b),
      (_) {},
      onPresentation: (runs) async {
        expect(runs.length, lessThanOrEqualTo(256));
        calls++;
        await store.addPresentation(id, runs);
      },
    );
    await store.finishPresentation(id);
    expect(calls, greaterThan(30));
    final rows = await store
        .customSelect(
          'SELECT start,body FROM blocks WHERE book_id=$id ORDER BY ordinal',
        )
        .get();
    expect(rows.map((r) => r.read<String>('body')).join(), canonical);
    final end = await store.windowAt(id, canonical.length - 10);
    expect(end.presentation, isNotEmpty);
    expect(end.text.endsWith('尾声。\n\n'), true);
  });
}
