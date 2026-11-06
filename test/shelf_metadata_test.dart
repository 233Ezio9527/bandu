import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/core/source_fingerprint.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/library_backup.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/shelf_repository.dart';
import 'package:bandu_reader/data/shelf_view_preferences.dart';
import 'package:bandu_reader/data/source_versions.dart';
import 'package:bandu_reader/data/selective_restore.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart' as raw;

import 'helpers/corrupt_backup.dart';

void main() {
  late Directory root;
  late ReaderStore store;
  late ShelfRepository shelf;
  var sequence = 0;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('bandu-shelf-metadata-');
    store = ReaderStore(File('${root.path}/reader.sqlite'));
    shelf = ShelfRepository(store, root);
  });
  tearDown(() async {
    await store.close();
    if (!root.path
        .split(Platform.pathSeparator)
        .last
        .startsWith('bandu-shelf-metadata-')) {
      throw StateError('Unexpected test root');
    }
    await root.delete(recursive: true);
  });
  Future<int> seed(String title, {String kind = 'text', String? text}) async {
    final body = text ?? '$title正文';
    final extension = kind == 'pdf'
        ? 'pdf'
        : kind == 'comic'
        ? 'cbz'
        : 'txt';
    final file = File('${root.path}/originals/${sequence++}.$extension');
    await file.parent.create(recursive: true);
    await file.writeAsString(body);
    final id = await store.addBook(title, file.path, kind: kind);
    await store.addBlocks(id, [TextBlock(0, 0, body)]);
    await store.setState(id, 'ready');
    final bytes = utf8.encode(body);
    await store.saveOriginalFingerprint(
      id,
      '原名.$extension',
      kind == 'comic' ? 'comic' : extension,
      SourceFingerprint('${sha256.convert(bytes)}', bytes.length),
    );
    return id;
  }

  test('author and logical types are independent from renderer and preserve original identities', () async {
    final novel = await seed('小说'),
        pdf = await seed('文档', kind: 'pdf'),
        comic = await seed('漫画', kind: 'comic');
    expect((await shelf.byId(comic))!.contentType, 'comic');
    expect((await shelf.byId(pdf))!.contentType, 'novel');
    final original = (await store.originalFingerprint(novel))!;
    await shelf.edit(
      novel,
      title: '显示名',
      group: '阅读',
      tags: ['保留'],
      author: '作者%_!',
      contentType: 'report',
    );
    final item = (await shelf.byId(novel))!;
    expect(item.book.kind, 'text');
    expect(item.author, '作者%_!');
    expect(item.contentType, 'report');
    expect((await store.originalFingerprint(novel))!.name, original.name);
    expect((await shelf.page(query: '%_!')).books.single.book.id, novel);
    expect(
      (await shelf.page(contentType: 'report')).books.single.book.id,
      novel,
    );
    expect(
      (await shelf.page(contentType: 'comic')).books.single.book.id,
      comic,
    );
    expect((await shelf.page(contentType: 'novel')).books.single.book.id, pdf);
    await shelf.edit(novel, title: '第二个显示名', group: '阅读', tags: []);
    expect((await shelf.byId(novel))!.author, '作者%_!');
    expect((await shelf.byId(novel))!.contentType, 'report');
    await expectLater(
      store.setShelfMetadata(novel, contentType: 'pdf'),
      throwsArgumentError,
    );
  });

  test(
    'recent sort records real reads without changing manual or title order',
    () async {
      final a = await seed('A'), c = await seed('C'), b = await seed('B');
      final manual = (await shelf.page()).books.map((v) => v.book.id).toList();
      await shelf.touchRead(a, atMillis: 100);
      await shelf.touchRead(c, atMillis: 200);
      expect(
        (await shelf.page(order: ShelfOrder.recent)).books
            .map((v) => v.book.id),
        [c, a, b],
      );
      expect(
        (await shelf.page(order: ShelfOrder.title)).books.map((v) => v.book.id),
        [a, b, c],
      );
      expect((await shelf.page()).books.map((v) => v.book.id), manual);
      await store.saveReadingState(b, const ReadingState(offset: 1));
      expect(
        (await shelf.page(order: ShelfOrder.recent)).books.first.book.id,
        b,
      );
      expect((await shelf.byId(b))!.lastRead, greaterThan(200));
      await shelf.touchRead(c, atMillis: 150);
      expect((await shelf.byId(c))!.lastRead, 200);
    },
  );

  test('batch grouping and additive tags commit together and rollback every book on invalid selection', () async {
    final a = await seed('A'), b = await seed('B'), c = await seed('C');
    await shelf.edit(a, title: 'A', group: '原组', tags: ['旧标签']);
    await shelf.batchEdit([a, b, a], group: '新组', addTags: ['新标签', '旧标签']);
    expect((await shelf.byId(a))!.tags, ['旧标签', '新标签']);
    expect((await shelf.byId(b))!.tags, ['新标签', '旧标签']);
    expect((await shelf.page(group: '新组', tag: '新标签')).total, 2);
    await shelf.trash(c, true);
    await expectLater(
      shelf.batchEdit([a, c], group: '不能落盘', addTags: ['失败']),
      throwsStateError,
    );
    expect((await shelf.byId(a))!.group, '新组');
    expect((await shelf.byId(a))!.tags, isNot(contains('失败')));
    expect(await shelf.groups(), isNot(contains('不能落盘')));
    await shelf.edit(
      b,
      title: 'B',
      group: '新组',
      tags: List.generate(12, (i) => '标签$i'),
    );
    await expectLater(
      shelf.batchEdit([a, b], group: '也不能落盘', addTags: ['超限']),
      throwsArgumentError,
    );
    expect((await shelf.byId(a))!.group, '新组');
    expect((await shelf.byId(a))!.tags, isNot(contains('超限')));
  });

  test(
    'manual group ordering survives rename and rejects incomplete permutations',
    () async {
      for (final name in ['Z', 'A', 'M']) {
        await shelf.saveGroup(name);
      }
      expect(await shelf.groups(), ['Z', 'A', 'M']);
      await shelf.moveGroup('M', 'Z');
      expect(await shelf.groups(), ['M', 'Z', 'A']);
      await shelf.saveGroup('新名', previous: 'Z');
      expect(await shelf.groups(), ['M', '新名', 'A']);
      await expectLater(shelf.reorderGroups(['M', 'A']), throwsArgumentError);
      expect(await shelf.groups(), ['M', '新名', 'A']);
      await shelf.reorderGroups(['A', '新名', 'M']);
      expect(await shelf.groups(), ['A', '新名', 'M']);
    },
  );

  test('immutable source update inherits family metadata and recent read without rewriting original name or old references', () async {
    final old = await seed('原书', text: '旧来源原文'),
        next = await seed('新文件', text: '新增。旧来源原文');
    await shelf.edit(
      old,
      title: '用户显示名',
      group: '分组',
      tags: ['标签'],
      author: '作者',
      contentType: 'report',
    );
    await shelf.touchRead(old, atMillis: 12345);
    await store.saveQuote(await store.selection(old, 0, 3));
    final versions = SourceVersions(store, Directory('${root.path}/originals'));
    await versions.publish(await versions.prepare(old), next);
    final current = (await shelf.byId(next))!;
    expect(current.author, '作者');
    expect(current.contentType, 'report');
    expect(current.lastRead, 12345);
    expect(current.group, '分组');
    expect(current.tags, ['标签']);
    expect(current.book.title, '用户显示名');
    expect((await shelf.page()).books.single.book.id, next);
    expect((await store.quotes(old)).single.bookId, old);
    expect((await store.originalFingerprint(next))!.name, '原名.txt');
    await shelf.touchRead(old, atMillis: 20000);
    expect((await shelf.byId(next))!.lastRead, 20000);
    expect((await shelf.byId(old))!.lastRead, 12345);
  });

  test('schema31 upgrades safely infer comic defaults and preserve existing shelf and canonical data', () async {
    final comic = await seed('漫画', kind: 'comic'),
        novel = await seed('文档', kind: 'pdf');
    await shelf.edit(novel, title: '改名', group: '旧组', tags: ['旧标签']);
    await store.close();
    final db = raw.sqlite3.open('${root.path}/reader.sqlite');
    try {
      for (final index in ['library_type_order', 'library_recent_order']) {
        db.execute('DROP INDEX $index');
      }
      for (final column in ['author', 'content_type', 'last_read']) {
        db.execute('ALTER TABLE book_library DROP COLUMN $column');
      }
      db.execute('ALTER TABLE shelf_groups DROP COLUMN sort_key');
      db.execute('PRAGMA user_version=31');
    } finally {
      db.close();
    }
    store = ReaderStore(File('${root.path}/reader.sqlite'));
    shelf = ShelfRepository(store, root);
    expect((await shelf.byId(comic))!.contentType, 'comic');
    final restored = (await shelf.byId(novel))!;
    expect(restored.contentType, 'novel');
    expect(restored.author, '');
    expect(restored.lastRead, 0);
    expect(restored.book.title, '改名');
    expect(restored.tags, ['旧标签']);
    expect(restored.group, '旧组');
    expect((await store.selection(novel, 0, 4)).text, '文档正文');
  });

  test('complete and selective restore preserve new metadata while device view preferences stay local', () async {
    final id = await seed('书');
    await shelf.edit(
      id,
      title: '报告书',
      group: '组',
      tags: ['标签'],
      author: '作者',
      contentType: 'report',
    );
    await shelf.touchRead(id, atMillis: 67890);
    await shelf.saveGroup('后组');
    await shelf.moveGroup('后组', '组');
    final views = ShelfViewPreferences(root);
    await views.save(
      const ShelfViewSettings(
        list: true,
        order: ShelfOrder.recent,
        contentType: 'report',
      ),
    );
    final backup = LibraryBackup(store, root, root);
    final archive = await backup.create(Directory('${root.path}/archive'));
    expect(
      latin1.decode(await archive.readAsBytes()),
      isNot(contains('device-shelf-view.json')),
    );
    final preview = await backup.inspect(archive);
    final service = SelectiveRestore(store, root, root);
    final catalog = await service.catalog(preview);
    final review = await service.review(preview, [
      RestoreDecision(
        familyId: catalog.incoming.single.id,
        action: RestoreAction.copy,
      ),
    ]);
    expect(review.blockers, isEmpty);
    final merged = await service.prepare(preview, review);
    final copyStore = ReaderStore(File('${merged.directory}/reader.sqlite'));
    try {
      final repo = ShelfRepository(copyStore, Directory(merged.directory));
      final books = (await repo.page(contentType: 'report')).books;
      expect(books.length, 2);
      expect(books.map((b) => b.author), ['作者', '作者']);
      expect(books.map((b) => b.lastRead), [67890, 67890]);
      expect(await repo.groups(), ['后组', '组']);
      final localPrefs = await ShelfViewPreferences(Directory(merged.directory))
          .load();
      expect(localPrefs.list, true);
      expect(localPrefs.order, ShelfOrder.recent);
      expect(
        await File('${merged.directory}/device-shelf-view.json').exists(),
        false,
      );
      final again = await LibraryBackup(
        copyStore,
        Directory(merged.directory),
        root,
      ).create(Directory('${merged.directory}/again'));
      final inspected = await backup.inspect(again);
      final rawDb = raw.sqlite3.open('${inspected.directory}/reader.sqlite');
      try {
        expect(
          rawDb
              .select(
                "SELECT count(*) n FROM book_library WHERE author='作者' AND content_type='report' AND last_read=67890",
              )
              .single['n'],
          2,
        );
      } finally {
        rawDb.close();
      }
    } finally {
      await copyStore.close();
    }
  });

  test('device preferences tolerate missing corrupt files and atomically replace saved state', () async {
    final prefs = ShelfViewPreferences(root);
    expect((await prefs.load()).list, false);
    await prefs.save(
      const ShelfViewSettings(list: true, order: ShelfOrder.title),
    );
    await prefs.save(
      const ShelfViewSettings(
        list: false,
        order: ShelfOrder.recent,
        contentType: 'comic',
      ),
    );
    final value = await prefs.load();
    expect(value.list, false);
    expect(value.order, ShelfOrder.recent);
    expect(value.contentType, 'comic');
    final file = File('${root.path}/device-shelf-view.json');
    await file.writeAsString('{broken');
    expect((await prefs.load()).order, ShelfOrder.manual);
    expect(await file.readAsString(), '{broken');
    await expectLater(
      prefs.save(const ShelfViewSettings(contentType: 'invalid')),
      throwsArgumentError,
    );
  });

  test(
    'archive inspection rejects malformed schema32 metadata before activation',
    () async {
      await seed('书');
      await shelf.saveGroup('组');
      final backup = LibraryBackup(store, root, root);
      final archive = await backup.create(Directory('${root.path}/valid'));
      final mutations = <String, void Function(raw.Database)>{
        'author-control': (db) =>
            db.execute("UPDATE book_library SET author=char(1)||'作者'"),
        'category': (db) {
          db.execute('PRAGMA ignore_check_constraints=ON');
          db.execute("UPDATE book_library SET content_type='pdf'");
        },
        'last-read': (db) {
          db.execute('PRAGMA ignore_check_constraints=ON');
          db.execute('UPDATE book_library SET last_read=-1');
        },
        'group-order': (db) =>
            db.execute("UPDATE shelf_groups SET sort_key='invalid'"),
        'missing-author': (db) =>
            db.execute('ALTER TABLE book_library DROP COLUMN author'),
        'future-schema': (db) => db.execute('PRAGMA user_version=33'),
      };
      for (final mutation in mutations.entries) {
        final corrupt = await corruptBackupDatabase(
          archive,
          Directory('${root.path}/${mutation.key}'),
          mutation.value,
        );
        await expectLater(
          backup.inspect(corrupt),
          throwsFormatException,
          reason: mutation.key,
        );
        expect((await activeLibrary(root)).path, root.path);
      }
    },
  );
}
