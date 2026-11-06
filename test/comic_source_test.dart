import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/core/comic_source.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:crypto/crypto.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const fixtures = 'test/fixtures/comics';
  late Directory temp;
  setUp(
    () async => temp = await Directory.systemTemp.createTemp('bandu-comics-'),
  );
  tearDown(() async => temp.delete(recursive: true));

  test('numeric filename ordering is stable, including leading zeros and large numbers', () {
    final names = [
      'chapter10/page1.png',
      'chapter2/page10.png',
      'chapter2/page2.png',
      'chapter2/page02.png',
      'chapter2/page1.png',
      'chapter1/page999999999999999999999999.png',
    ];
    names.sort(naturalPageCompare);
    expect(names, [
      'chapter1/page999999999999999999999999.png',
      'chapter2/page1.png',
      'chapter2/page2.png',
      'chapter2/page02.png',
      'chapter2/page10.png',
      'chapter10/page1.png',
    ]);
  });
  test('directory metadata is ordered, hidden sidecars ignored; individual pages match Python bytes', () async {
    final pages = await indexComicArchive('$fixtures/natural.cbz');
    expect(pages.map((p) => p.name), [
      'volume 1/page1.png',
      'volume 1/page2.png',
      'volume 1/page10.png',
    ]);
    final expected =
        jsonDecode(await File('$fixtures/expected.json').readAsString()) as Map;
    for (final page in pages) {
      final target = '${temp.path}/${page.ordinal}.png';
      await extractComicPageInWorker('$fixtures/natural.cbz', page, target);
      expect(
        sha256.convert(await File(target).readAsBytes()).toString(),
        expected[page.name],
      );
      expect(ComicPageRef.fromRow(page.toRow()).toRow(), page.toRow());
    }
  });
  test('ZIP64 local headers support direct indexed extraction', () async {
    final page = (await indexComicArchive('$fixtures/forced64.cbz')).single;
    final target = '${temp.path}/page.png';
    await extractComicPageInWorker('$fixtures/forced64.cbz', page, target);
    expect(
      await File(target).readAsBytes(),
      await File('$fixtures/page1.png').readAsBytes(),
    );
  });
  for (final name in [
    'traversal.cbz',
    'duplicates.cbz',
    'no-images.zip',
    'false-count.cbz',
  ]) {
    test('$name is rejected before exposing a readable index', () async {
      await expectLater(
        indexComicArchive('$fixtures/$name'),
        throwsA(isA<FormatException>()),
      );
    });
  }
  test('CRC failure removes partial output and never replaces an existing published image', () async {
    final pages = await indexComicArchive('$fixtures/bad-crc.cbz');
    final page = pages.singleWhere((p) => p.name.endsWith('page10.png'));
    final target = File('${temp.path}/page.png');
    await target.writeAsString('preserve');
    await expectLater(
      extractComicPageInWorker('$fixtures/bad-crc.cbz', page, target.path),
      throwsA(isA<FormatException>()),
    );
    expect(await target.readAsString(), 'preserve');
    expect(await File('${target.path}.partial').exists(), isFalse);
  });
  test('changed source header is rejected using its stored binding', () async {
    final source = await File('$fixtures/natural.cbz')
        .copy('${temp.path}/changed.cbz');
    final page = (await indexComicArchive(source.path)).first;
    final file = await source.open(mode: FileMode.append);
    await file.setPosition(page.headerOffset + 30);
    await file.writeByte(65);
    await file.close();
    await expectLater(
      extractComicPageInWorker(source.path, page, '${temp.path}/page.png'),
      throwsA(isA<FormatException>()),
    );
  });
  test(
    'comic rows are bounded, source-checked and separate from canonical text',
    () async {
      final store = ReaderStore.forTest(NativeDatabase.memory());
      try {
        const source = '$fixtures/natural.cbz';
        final id = await store.addBook('comic', source, kind: 'comic');
        final pages = await indexComicArchive(source);
        await expectLater(
          store.saveComicIndex(id, pages, path: 'wrong.cbz'),
          throwsStateError,
        );
        await store.saveComicIndex(id, pages, path: source);
        final book = (await store.books()).single;
        expect(book.kind, 'comic');
        expect(book.units, 3);
        expect(book.blocks, 0);
        expect(book.state, 'ready');
        expect(
          (await store.comicPages(id, start: 1, count: 1)).single.name,
          'volume 1/page2.png',
        );
        expect(await store.comicPages(id, start: 3), isEmpty);
        await expectLater(
          store.comicPages(id, start: 0, count: 129),
          throwsArgumentError,
        );
        await expectLater(
          store.saveComicIndex(id, pages, path: source),
          throwsStateError,
        );
        expect((await store.window(id, 0)).blocks, isEmpty);
      } finally {
        await store.close();
      }
    },
  );
}
