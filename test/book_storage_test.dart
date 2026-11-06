import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/book_storage.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/shelf_repository.dart';
import 'package:flutter_test/flutter_test.dart';

Future<void> fixture(
  Future<void> Function(Directory, ReaderStore, int) run,
) async {
  final parent = Directory('D:/codex-toolchains/temp/bandu');
  await parent.create(recursive: true);
  final root = await parent.createTemp('book-storage-v042-');
  final store = ReaderStore(File('${root.path}/reader.sqlite'));
  try {
    final source = File('${root.path}/originals/source.txt');
    await source.parent.create(recursive: true);
    await source.writeAsString('银狐沿河行走。');
    final id = await store.addBook('合成原书', source.path);
    await store.addBlocks(id, [const TextBlock(0, 0, '银狐沿河行走。')]);
    await store.setState(id, 'ready');
    await run(root, store, id);
  } finally {
    await store.close();
    if (!root.path
        .replaceAll('\\', '/')
        .contains('/temp/bandu/book-storage-v042-')) {
      throw StateError('Unexpected fixture');
    }
    await root.delete(recursive: true);
  }
}

Future<File> cache(Directory root, String relative, String body) async {
  final file = File(
    '${root.path}/originals/.bandu-epub-cache/source.txt/$relative',
  );
  await file.parent.create(recursive: true);
  await file.writeAsString(body);
  return file;
}

void main() {
  test(
    'per-book aggregates count encoded content without returning body or database overhead',
    () => fixture((root, store, id) async {
      await store.saveQuote(await store.selection(id, 0, 2));
      final value = await BookStorage(store, root).usage(id);
      expect(value.book.book.id, id);
      expect(value.contentBytes['正文'], utf8.encode('银狐沿河行走。').length);
      expect(
        value.contentBytes['阅读记录与设置'],
        greaterThanOrEqualTo(utf8.encode('银狐').length),
      );
      expect(value.exclusiveFiles, utf8.encode('银狐沿河行走。').length);
      expect(value.sharedFiles, 0);
      expect(value.sharedFontBytes, 0);
      expect(value.cache.files, 0);
      expect(value.unavailable, 0);
      expect((await store.usageTotals()).attempts, 0);
    }),
  );
  test(
    'shared original and cover are counted as shared, including recycled references',
    () => fixture((root, store, id) async {
      final path = (await store.books()).single.path;
      final other = await store.addBook('共用原文件', path);
      await store.setState(other, 'ready');
      final shelf = ShelfRepository(store, root);
      final cover = File('${root.path}/covers/1-123.png');
      await cover.parent.create(recursive: true);
      await cover.writeAsBytes([1, 2, 3]);
      await shelf.cover(id, '1-123.png');
      await shelf.cover(other, '1-123.png');
      await shelf.trash(other, true);
      final value = await BookStorage(store, root).usage(id);
      expect(value.exclusiveFiles, 0);
      expect(value.sharedFiles, utf8.encode('银狐沿河行走。').length + 3);
    }),
  );
  test(
    'preview then cleanup removes only cache files, preserving raw source, quotes, AI and unrelated caches',
    () => fixture((root, store, id) async {
      final first = await cache(root, '插图/a.png', 'one');
      final second = await cache(root, 'b.png', 'two');
      final unrelated = File(
        '${root.path}/originals/.bandu-epub-cache/other.txt/a.png',
      );
      await unrelated.parent.create(recursive: true);
      await unrelated.writeAsString('retained');
      await store.saveQuote(await store.selection(id, 0, 2));
      final storage = BookStorage(store, root);
      final preview = await storage.previewCache(id);
      expect(preview.files, 2);
      expect(preview.bytes, 6);
      expect(preview.affected, ['合成原书']);
      expect(await storage.clearCache(preview), 6);
      expect(await first.exists(), false);
      expect(await second.exists(), false);
      expect(await unrelated.readAsString(), 'retained');
      expect(
        await File((await store.books()).single.path).readAsString(),
        '银狐沿河行走。',
      );
      expect((await store.quotes(id)).single.text, '银狐');
      expect((await store.usageTotals()).attempts, 0);
      expect((await storage.previewCache(id)).files, 0);
    }),
  );
  test(
    'changed cache invalidates preview and deletes nothing',
    () => fixture((root, store, id) async {
      final first = await cache(root, 'a.png', 'original');
      final storage = BookStorage(store, root);
      final preview = await storage.previewCache(id);
      final added = await cache(root, 'new.png', 'new');
      await expectLater(storage.clearCache(preview), throwsStateError);
      expect(await first.readAsString(), 'original');
      expect(await added.readAsString(), 'new');
    }),
  );
  test(
    'preview cannot be replayed against another library',
    () => fixture((root, store, id) async {
      await cache(root, 'a.png', 'retained');
      final preview = await BookStorage(store, root).previewCache(id);
      final other = Directory('${root.path}/unrelated');
      await other.create();
      await expectLater(
        BookStorage(store, other).clearCache(preview),
        throwsStateError,
      );
      expect((await BookStorage(store, root).previewCache(id)).files, 1);
    }),
  );
  test(
    'source outside originals cannot confer access to cache with the same basename',
    () => fixture((root, store, id) async {
      final retained = await cache(root, 'a.png', 'retained');
      await store.customStatement('UPDATE books SET path=? WHERE id=?', [
        '${root.path}/source.txt',
        id,
      ]);
      final storage = BookStorage(store, root),
          preview = await storage.previewCache(id);
      expect(preview.files, 0);
      await expectLater(storage.clearCache(preview), throwsStateError);
      expect(await retained.readAsString(), 'retained');
      expect((await storage.usage(id)).unavailable, 1);
    }),
  );
  test(
    'recycled books stay recycled after statistics and cache cleanup',
    () => fixture((root, store, id) async {
      await ShelfRepository(store, root).trash(id, true);
      await cache(root, 'a.png', 'discardable');
      final storage = BookStorage(store, root), value = await storage.usage(id);
      expect(value.book.trashed, true);
      await storage.clearCache(value.cache);
      expect((await ShelfRepository(store, root).byId(id))!.trashed, true);
      expect(await store.books(), isEmpty);
      expect((await ShelfRepository(store, root).page(trash: true)).total, 1);
    }),
  );
  test(
    'missing original keeps the last cached images available',
    () => fixture((root, store, id) async {
      final retained = await cache(root, 'a.png', 'retained');
      final storage = BookStorage(store, root),
          preview = await storage.previewCache(id);
      final source = File((await store.books()).single.path);
      await source.delete();
      await expectLater(storage.clearCache(preview), throwsStateError);
      expect(await retained.readAsString(), 'retained');
    }),
  );
  test(
    'new shared-book reference invalidates the affected-book preview',
    () => fixture((root, store, id) async {
      final retained = await cache(root, 'a.png', 'retained');
      final storage = BookStorage(store, root),
          preview = await storage.previewCache(id);
      final source = (await store.books()).single.path;
      final other = await store.addBook('新关联书', source);
      await store.setState(other, 'ready');
      await expectLater(storage.clearCache(preview), throwsStateError);
      expect(await retained.exists(), true);
      expect((await storage.previewCache(id)).affected.length, 2);
    }),
  );
  test(
    'report versions and note drafts are attributed through their owning book',
    () => fixture((root, store, id) async {
      await store.customStatement(
        "INSERT INTO reports(id,book_id,revision,dependency,settings_json,focus,status,created,updated) VALUES(1,?,0,'','{}','','complete','','')",
        [id],
      );
      await store.customStatement(
        "INSERT INTO report_nodes(id,report_id,level,ordinal,status) VALUES(1,1,0,0,'complete')",
      );
      await store.customStatement(
        "INSERT INTO report_versions(node_id,status,content,profile_json,created,updated) VALUES(1,'complete','中文报告正文','{}','','')",
      );
      await store.customStatement('INSERT INTO idea_drafts VALUES(?,?)', [
        'summary:$id',
        '本书点子草稿',
      ]);
      final storage = BookStorage(store, root), value = await storage.usage(id);
      expect(
        value.contentBytes['报告'],
        greaterThanOrEqualTo(utf8.encode('中文报告正文').length),
      );
      expect(
        value.contentBytes['灵感与历史'],
        greaterThanOrEqualTo(utf8.encode('本书点子草稿').length),
      );
      final other = await store.addBook(
        '其他书',
        '${root.path}/originals/other.txt',
      );
      await store.setState(other, 'ready');
      final independent = await storage.usage(other);
      expect(independent.contentBytes['报告'], 0);
      expect(independent.contentBytes['灵感与历史'], 0);
    }),
  );
}
