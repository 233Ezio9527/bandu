import 'dart:async';
import 'dart:io';

import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:path/path.dart' as p;

void main() {
  test('close drains active, nested and queued transactions before disconnecting the native database', () async {
    final root = await Directory.systemTemp.createTemp('bandu-close-');
    final path = p.join(root.path, 'reader.sqlite');
    final store = ReaderStore(File(path));
    final entered = Completer<void>(), release = Completer<void>();
    try {
      final book = await store.addBook('原书', '/source.txt');
      await store.addBlocks(book, [const TextBlock(0, 0, '原始正文')]);
      final active = store.transaction(() async {
        entered.complete();
        await release.future;
        await store.transaction(
          () => store.customStatement('UPDATE books SET title=? WHERE id=?', [
            '内层完成',
            book,
          ]),
        );
      });
      await entered.future;
      final queued = store.transaction(() async {
        await store.customStatement('UPDATE books SET title=? WHERE id=?', [
          '排队完成',
          book,
        ]);
        await store.recordReadingVisit(book, 'closing-session', 2);
      });
      var finished = false;
      final closing = store.close()..then((_) => finished = true);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(finished, false);
      expect(identical(store.close(), closing), true);
      release.complete();
      await Future.wait([active, queued, closing]);
      final raw = sqlite3.open(path, mode: OpenMode.readOnly);
      expect(raw.select('SELECT title FROM books').single['title'], '排队完成');
      expect(
        raw.select('SELECT position FROM reading_visits').single['position'],
        2,
      );
      expect(raw.select('PRAGMA integrity_check').single.values.single, 'ok');
      raw.close();
      await expectLater(store.transaction(() async {}), throwsStateError);
    } finally {
      if (!release.isCompleted) release.complete();
      await store.close();
      await root.delete(recursive: true);
    }
  });
  test(
    'transaction failures still reach their owner and roll back before close',
    () async {
      final root = await Directory.systemTemp.createTemp('bandu-close-fail-');
      final path = p.join(root.path, 'reader.sqlite');
      final store = ReaderStore(File(path));
      try {
        final book = await store.addBook('保留原名', '/source.txt');
        await expectLater(
          store.transaction(() async {
            await store.customStatement('UPDATE books SET title=? WHERE id=?', [
              '不应提交',
              book,
            ]);
            throw StateError('planned failure');
          }),
          throwsStateError,
        );
        await store.close();
        final raw = sqlite3.open(path, mode: OpenMode.readOnly);
        expect(raw.select('SELECT title FROM books').single['title'], '保留原名');
        raw.close();
      } finally {
        await store.close();
        await root.delete(recursive: true);
      }
    },
  );
}
