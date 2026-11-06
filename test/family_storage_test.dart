import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/core/source_fingerprint.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/book_storage.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/shelf_repository.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

import 'book_storage_test.dart' show fixture;

class _UpdatingStorage extends BookStorage {
  _UpdatingStorage(super.store, super.root, this.update);
  final Future<void> Function() update;
  bool changed = false;
  @override
  Future<BookStorageUsage> usage(int bookId) async {
    final result = await super.usage(bookId);
    if (!changed) {
      changed = true;
      await update();
    }
    return result;
  }
}

void main() {
  Future<void> identify(ReaderStore store, int id, String text) =>
      store.saveOriginalFingerprint(
        id,
        '逻辑书.txt',
        'txt',
        SourceFingerprint(
          sha256.convert(utf8.encode(text)).toString(),
          utf8.encode(text).length,
        ),
      );
  Future<int> next(
    Directory root,
    ReaderStore store,
    int previous,
    String text,
  ) async {
    final file = await File(
      '${root.path}/originals/next-${DateTime.now().microsecondsSinceEpoch}.txt',
    ).writeAsString(text);
    final id = await store.addBook('逻辑书', file.path);
    await store.addBlocks(id, [TextBlock(0, 0, text)]);
    await store.setState(id, 'ready');
    await identify(store, id, text);
    await store.publishSourceVersion(
      await store.sourceUpdateTarget(previous),
      id,
    );
    return id;
  }

  test(
    'family totals include retained canonical contents and deduplicate a cover shared by its versions',
    () => fixture((root, store, old) async {
      const oldText = '银狐沿河行走。', newText = '新增序言。银狐沿河行走。';
      await identify(store, old, oldText);
      final cover = File('${root.path}/covers/$old-1.png');
      await cover.parent.create();
      await cover.writeAsBytes(
        await File('test/fixtures/epub-image-only/green.png').readAsBytes(),
      );
      final shelf = ShelfRepository(store, root);
      await shelf.cover(old, '$old-1.png');
      final current = await next(root, store, old, newText);
      await shelf.cover(current, '$old-1.png');
      final progress = <int>[];
      final value = await BookStorage(store, root).familyUsage(
        current,
        onProgress: (done, total) {
          expect(total, 2);
          progress.add(done);
        },
      );
      expect(value.currentBookId, current);
      expect(value.versions, 2);
      expect(value.contentBytes['正文'], utf8.encode(oldText + newText).length);
      expect(
        value.exclusiveFiles,
        utf8.encode(oldText + newText).length + await cover.length(),
      );
      expect(value.sharedFiles, 0);
      expect(value.unavailable, 0);
      expect(progress, [1, 2]);
      expect((await store.readStatistics(old)).units, 0);
      expect((await store.readStatistics(current)).units, 0);
    }),
  );
  test(
    'references outside the family keep a shared original and shared cover separate from exclusive bytes',
    () => fixture((root, store, old) async {
      const text = '银狐沿河行走。';
      await identify(store, old, text);
      final shelf = ShelfRepository(store, root);
      final cover = File('${root.path}/covers/$old-1.png');
      await cover.parent.create();
      await cover.writeAsBytes([1, 2, 3]);
      await shelf.cover(old, '$old-1.png');
      final current = await next(root, store, old, '新版。$text');
      await shelf.cover(current, '$old-1.png');
      final other = await store.addBook(
        '另一书',
        (await shelf.byId(old))!.book.path,
      );
      await shelf.cover(other, '$old-1.png');
      final value = await BookStorage(store, root).familyUsage(old);
      expect(value.versions, 2);
      expect(value.sharedFiles, utf8.encode(text).length + 3);
      expect(value.exclusiveFiles, utf8.encode('新版。$text').length);
      expect(value.cacheFiles, 0);
    }),
  );
  test(
    'paged family accounting retains bounded source pages and cancellation never deletes files',
    () => fixture((root, store, old) async {
      await identify(store, old, '银狐沿河行走。');
      var current = old;
      for (var i = 2; i <= 23; i++) {
        current = await next(root, store, current, '原文第 $i 版');
      }
      var cancelled = false;
      await expectLater(
        BookStorage(store, root).familyUsage(
          current,
          cancelled: () => cancelled,
          onProgress: (_, _) => cancelled = true,
        ),
        throwsStateError,
      );
      final value = await BookStorage(store, root).familyUsage(current);
      expect(value.versions, 23);
      expect(await Directory('${root.path}/originals').list().length, 23);
      expect((await shelfCount(store, root)), 1);
      expect((await store.usageTotals()).attempts, 0);
    }),
  );
  test(
    'a source update during accounting invalidates the mixed result',
    () => fixture((root, store, old) async {
      await identify(store, old, '银狐沿河行走。');
      final storage = _UpdatingStorage(store, root, () async {
        await next(root, store, old, '新的版本。');
      });
      await expectLater(storage.familyUsage(old), throwsStateError);
      expect(storage.changed, true);
      expect((await store.bookVersionPage(old)).length, 2);
    }),
  );
}

Future<int> shelfCount(ReaderStore store, Directory root) async =>
    (await ShelfRepository(store, root).page()).total;
