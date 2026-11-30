import 'dart:io';

import 'package:bandu_reader/core/pdf_text.dart';
import 'package:bandu_reader/core/read_scope.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/core/text_filter_policy.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/graph/graph_source.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  late ReaderStore store;
  late Directory root;
  late GraphSource graph;

  setUp(() async {
    store = ReaderStore.forTest(NativeDatabase.memory());
    root = await Directory.systemTemp.createTemp('bandu-graph-source-');
    graph = GraphSource(store, root);
  });
  tearDown(() async {
    await graph.close();
    await store.close();
    await root.delete(recursive: true);
  });

  Future<int> add(String text, {String path = 'test.txt'}) async {
    final id = await store.addBook('测试', path);
    await store.addBlocks(id, [TextBlock(0, 0, text)]);
    await store.setState(id, 'ready');
    return id;
  }

  test('seek skips unread gaps; rewind hides later packets; caches reopen incrementally', () async {
    final book = await add('甲乙丙丁ABCD戊己庚辛');
    await store.markRead(book, [
      const SourceRange(0, 4),
      const SourceRange(8, 12),
    ]);
    final first = await graph.scope(book, 12);
    expect(first.readUnits, 8);
    final chunks = await graph.missing(first).toList();
    expect(chunks.map((c) => c.text), ['甲乙丙丁', '戊己庚辛']);
    await graph.save(first, chunks.first, {'proof': '乙'});
    await graph.save(first, chunks.last, {'proof': '辛'});
    await graph.close();
    graph = GraphSource(store, root);
    final rewind = await graph.scope(book, 10);
    expect(rewind.identity, first.identity);
    expect(rewind.visibilityKey, isNot(first.visibilityKey));
    expect(
      (await graph.fragments(rewind).toList()).map((f) => f.payload['proof']),
      ['乙'],
    );
    expect(await graph.permits(rewind, chunks.last), isFalse);
    final prefix = await graph.missing(rewind).single;
    expect((prefix.start, prefix.end, prefix.text), (8, 10, '戊己'));
    await graph.save(rewind, prefix, {'proof': '戊'});
    final resumed = await graph.scope(book, 12);
    expect(resumed.visibilityKey, first.visibilityKey);
    expect(await graph.missing(resumed).isEmpty, isTrue);
    expect((await graph.fragments(resumed).toList()).map((f) => f.chunk.end), [
      4,
      12,
    ]);
    await store.markRead(book, [const SourceRange(4, 8)]);
    expect(
      (await graph.missing(await graph.scope(book, 12)).single).text,
      'ABCD',
    );
  });

  test('filter and image boundaries preserve exact citation positions and invalidate old output', () async {
    final book = await add('山中隐语甲图乙同窗', path: 'a.epub');
    await store.markRead(book, [const SourceRange(0, 9)]);
    final original = await graph.scope(book, 9);
    final old = await graph.missing(original).single;
    await graph.save(original, old, {'name': '隐语'});
    await store.saveTextFilters(book, [const TextFilterRule('隐语')]);
    await store.customStatement(
      'INSERT INTO epub_runs(book_id,start,end,style,image) VALUES(?,?,?,?,?)',
      [book, 5, 6, '{}', 'pic.jpg'],
    );
    final safe = await graph.scope(book, 9);
    expect(safe.identity, isNot(original.identity));
    expect(await graph.fragments(safe).isEmpty, isTrue);
    expect(
      (await graph.missing(safe).toList()).map((c) => (c.start, c.end, c.text)),
      [(0, 2, '山中'), (4, 5, '甲'), (6, 9, '乙同窗')],
    );
    await expectLater(graph.save(original, old, {}), throwsStateError);
    expect(await graph.permits(safe, old), isFalse);
  });

  test(
    'equal-length read changes are distinct, deleted slices cannot return',
    () async {
      final book = await add('甲乙丙丁戊己');
      await store.markRead(book, [const SourceRange(0, 3)]);
      final first = await graph.scope(book, 6);
      final old = await graph.missing(first).single;
      await graph.save(first, old, {'name': '甲'});
      await store.customStatement('DELETE FROM read_ranges WHERE book_id=?', [
        book,
      ]);
      await store.markRead(book, [const SourceRange(3, 6)]);
      final next = await graph.scope(book, 6);
      expect(next.readUnits, first.readUnits);
      expect(next.visibilityKey, isNot(first.visibilityKey));
      expect(await graph.fragments(next).isEmpty, isTrue);
      expect(await graph.permits(first, old), isFalse);
      expect((await graph.missing(next).single).text, '丁戊己');
    },
  );

  test(
    'UTF-16 chunks never split a surrogate pair; blank source is not sent',
    () async {
      final body = '${'甲' * 2047}🌱乙${' ' * 2048}';
      final book = await add(body, path: 'example.md');
      await store.markRead(book, [SourceRange(0, body.length)]);
      final scope = await graph.scope(book, body.length);
      final parts = await graph.missing(scope).toList();
      expect(parts.first.end, 2047);
      expect(parts[1].text.startsWith('🌱乙'), isTrue);
      expect(
        parts.every(
          (c) =>
              c.end - c.start <= GraphSource.maxUnits &&
              c.text == body.substring(c.start, c.end),
        ),
        isTrue,
      );
      expect(parts.every((c) => c.text.trim().isNotEmpty), isTrue);
    },
  );

  test(
    'a scanned PDF page has no text and native indexed text can be cited',
    () async {
      final book = await store.addBook('PDF', 'a.pdf', kind: 'pdf');
      await store.preparePdfIndex(book, 'a.pdf', 2);
      await store.appendPdfPage(
        book,
        'a.pdf',
        PdfCanonicalPage(
          ordinal: 0,
          start: 0,
          text: '',
          width: 380,
          height: 500,
          rotation: 0,
        ),
      );
      expect(await graph.missing(await graph.scope(book, 20)).isEmpty, isTrue);
      await store.appendPdfPage(
        book,
        'a.pdf',
        PdfCanonicalPage(
          ordinal: 1,
          start: 0,
          text: '石桥和城门',
          width: 380,
          height: 500,
          rotation: 0,
        ),
      );
      await store.markRead(book, [const SourceRange(0, 5)]);
      expect(
        (await graph.missing(await graph.scope(book, 5)).single).text,
        '石桥和城门',
      );
    },
  );

  test(
    'prefer near-end sentence boundary, retain closing quote and exact offsets',
    () async {
      final prefix = '${'甲' * 1980}。”';
      final tail = '韩梅与韩霜是姐妹${'乙' * 100}';
      final book = await add(prefix + tail);
      await store.markRead(book, [SourceRange(0, prefix.length + tail.length)]);
      final pieces = await graph
          .missing(await graph.scope(book, prefix.length + tail.length))
          .toList();
      expect(pieces.map((c) => c.text), [prefix, tail]);
      expect(pieces.last.start, prefix.length);
    },
  );

  test('filter matches across both storage and graph chunk edges', () async {
    final book = await store.addBook('分块规则', 'edge.md');
    final left = '${'甲' * 2047}石', right = '门　乙';
    await store.addBlocks(book, [
      TextBlock(0, 0, left),
      TextBlock(1, left.length, right),
    ]);
    await store.setState(book, 'ready');
    await store.markRead(book, [SourceRange(0, left.length + right.length)]);
    await store.saveTextFilters(book, [const TextFilterRule('石门')]);
    final scope = await graph.scope(book, left.length + right.length);
    final pieces = await graph.missing(scope).toList();
    expect(pieces.map((c) => (c.start, c.end)), [(0, 2047), (2049, 2051)]);
    expect(pieces.map((c) => c.text).join(), '${'甲' * 2047}　乙');
  });

  test(
    'old response cannot follow a changed canonical block or a different book',
    () async {
      final book = await add('甲乙同窗');
      await store.markRead(book, [const SourceRange(0, 4)]);
      final first = await graph.scope(book, 4);
      final chunk = await graph.missing(first).single;
      await graph.save(first, chunk, {'quote': '甲乙'});
      // A selective restore can replace a book's blocks. The preserved id alone
      // never proves its generated citations still match.
      await store.customStatement('UPDATE blocks SET body=? WHERE book_id=?', [
        '新版原文',
        book,
      ]);
      expect(await graph.fragments(first).isEmpty, isTrue);
      expect(await graph.permits(first, chunk), isFalse);
      expect((await graph.missing(first).single).text, '新版原文');
      final other = await add('甲乙同窗');
      await store.markRead(other, [const SourceRange(0, 4)]);
      final separate = await graph.scope(other, 4);
      expect(await graph.permits(separate, chunk), isFalse);
      expect(await graph.fragments(separate).isEmpty, isTrue);
      final family = (await store.bookVersion(book)).familyId;
      await store.customStatement(
        'UPDATE book_families SET current_book_id=NULL WHERE current_book_id=?',
        [other],
      );
      await store.customStatement(
        'UPDATE book_families SET current_book_id=? WHERE id=?',
        [other, family],
      );
      for (final kind in ['report', 'comic']) {
        await store.customStatement(
          'UPDATE book_library SET content_type=? WHERE book_id=?',
          [kind, other],
        );
        await expectLater(graph.scope(book, 4), throwsStateError);
        await expectLater(graph.fragments(first).toList(), throwsStateError);
      }
    },
  );

  test('purge avoids creating an empty cache and rejects in-flight writes from an old scope', () async {
    final book = await add('原文甲乙'), other = await add('另一书');
    await store.markRead(book, [const SourceRange(0, 4)]);
    final unbornScope = await graph.scope(book, 4);
    final unbornChunk = await graph.missing(unbornScope).single;
    final firstCleanup = GraphSource(store, root);
    await firstCleanup.purge(book);
    await firstCleanup.close();
    await expectLater(
      graph.save(unbornScope, unbornChunk, {}),
      throwsStateError,
    );
    expect(await Directory(p.join(root.path, 'graph-cache')).exists(), isFalse);
    await store.markRead(other, [const SourceRange(0, 3)]);
    final first = await graph.scope(book, 4),
        second = await graph.scope(other, 3);
    final old = await graph.missing(first).single;
    await graph.save(first, old, {'name': '甲'});
    await graph.save(second, await graph.missing(second).single, {'name': '乙'});
    final cleanup = GraphSource(store, root);
    await cleanup.purge(book);
    await cleanup.close();
    await expectLater(graph.save(first, old, {}), throwsStateError);
    expect(await graph.fragments(await graph.scope(book, 4)).isEmpty, isTrue);
    expect((await graph.fragments(second).single).payload['name'], '乙');
    await store.customStatement(
      'UPDATE book_library SET trashed=1 WHERE book_id=?',
      [other],
    );
    await expectLater(graph.fragments(second).toList(), throwsStateError);
  });
}
