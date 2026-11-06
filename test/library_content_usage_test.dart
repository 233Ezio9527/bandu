import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/book_storage.dart';
import 'package:bandu_reader/data/library_content_usage.dart';
import 'package:bandu_reader/data/library_files.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/shelf_repository.dart';
import 'package:bandu_reader/ideas/repository.dart';
import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

import 'book_storage_test.dart' show fixture;
import 'helpers/report_access_fixture.dart';

class _RecordingStore extends ReaderStore {
  _RecordingStore() : super.forTest(NativeDatabase.memory());
  final selects = <String>[];
  @override
  Selectable<QueryRow> customSelect(
    String query, {
    List<Variable> variables = const [],
    Set<ResultSetImplementation> readsFrom = const {},
  }) {
    selects.add(query);
    return super.customSelect(
      query,
      variables: variables,
      readsFrom: readsFrom,
    );
  }
}

Future<int> add(
  ReaderStore store,
  String title,
  String path,
  String text,
) async {
  final book = await store.addBook(title, path);
  await store.addBlocks(book, [TextBlock(0, 0, text)]);
  await store.setState(book, 'ready');
  return book;
}

Future<void> versions(ReaderStore store, int old, int current) async {
  final previous = await store.bookVersion(old),
      next = await store.bookVersion(current);
  await store.customStatement(
    'UPDATE book_families SET current_book_id=NULL WHERE id=?',
    [next.familyId],
  );
  await store.customStatement(
    'UPDATE book_versions SET family_id=?,revision=2,parent_book_id=? WHERE book_id=?',
    [previous.familyId, old, current],
  );
  await store.customStatement(
    'UPDATE book_families SET current_book_id=? WHERE id=?',
    [current, previous.familyId],
  );
}

void main() {
  test('real analysis, explanation branches/drafts, ideas and report versions stay in separate global/per-book categories', () async {
    final store = _RecordingStore();
    try {
      final seed = await seedReportAccessFixture(store);
      final explanation = await seed.repository.create(
        seed.source,
        const ApiProfile(
          id: 'p',
          name: '离线',
          baseUrl: 'https://example.invalid',
          model: 'm',
        ),
        const CompanionSettings(),
      );
      const answer = '解释与聊天版本🦊';
      await seed.repository.save(
        explanation.update(content: answer, status: 'complete'),
      );
      await store.customStatement('INSERT INTO ai_drafts VALUES(?,?)', [
        explanation.id,
        '独立聊天草稿',
      ]);
      await IdeaRepository(store).add(seed.book, '个人原始灵感', []);
      await store.customStatement('INSERT INTO idea_drafts VALUES(?,?)', [
        'summary:${seed.book}',
        '读者总结草稿',
      ]);
      await store.customStatement(
        "INSERT INTO reports(id,book_id,revision,dependency,settings_json,focus,status,created,updated) VALUES(1,?,0,'','{}','','complete','','')",
        [seed.book],
      );
      await store.customStatement(
        "INSERT INTO report_nodes(id,report_id,level,ordinal,status) VALUES(1,1,0,0,'complete')",
      );
      await store.customStatement(
        "INSERT INTO report_versions(node_id,status,content,profile_json,created,updated) VALUES(1,'complete','独立报告正文','{}','','')",
      );
      final reader = LibraryContentUsageReader(store);
      final all = await reader.all(), book = await reader.book(seed.book);
      for (final category in ['解析资料', '解释与聊天版本', '灵感与历史', '报告']) {
        expect(book[category], greaterThan(0));
        expect(all.categories[category]!['书架当前原文'], book[category]);
        expect(all.categories[category]!['回收站'], 0);
      }
      expect(book['解释与聊天版本'], greaterThan(utf8.encode(answer).length));
      expect(book['报告'], greaterThanOrEqualTo(utf8.encode('独立报告正文').length));
      expect(book.containsKey('AI 解释与解析报告'), false);
      expect(all.scopeBytes('全库公共记录'), greaterThan(0));
      expect((await store.usageTotals()).attempts, 0);
    } finally {
      await store.close();
    }
  });

  test('8MiB image and embedded-NUL/astral text use numeric octet aggregates without selecting payloads into Dart', () async {
    final store = _RecordingStore();
    try {
      const body = '中文\u0000🦊正文';
      final book = await add(store, '字节验证', '/synthetic/source.md', body);
      final reader = LibraryContentUsageReader(store);
      final before = await reader.all();
      final blob = Uint8List(8 * 1024 * 1024);
      await store.customStatement(
        'INSERT INTO markdown_assets VALUES(?,?,?,?,?)',
        [book, 'large.png', blob, 'a' * 64, ''],
      );
      store.selects.clear();
      final after = await reader.all();
      expect(after.categories['正文']!['书架当前原文'], utf8.encode(body).length);
      expect(
        after.total - before.total,
        blob.length + utf8.encode('large.png').length + 64,
      );
      final aggregates = store.selects
          .where((sql) => sql.contains('FROM markdown_assets t'))
          .toList();
      expect(aggregates, hasLength(1));
      expect(aggregates.single, contains('sum('));
      expect(aggregates.single, contains('octet_length(t."bytes")'));
      expect(aggregates.single, isNot(contains('SELECT t.bytes')));
      expect(
        after.categories.values
            .expand((row) => row.values)
            .every((n) => n >= 0),
        true,
      );
    } finally {
      await store.close();
    }
  });

  test('current, retained source versions, recycled family and unattached global drafts form disjoint payload scopes', () async {
    final store = _RecordingStore();
    try {
      final old = await add(store, '旧版', '/synthetic/old.txt', '旧原文');
      final current = await add(store, '当前', '/synthetic/new.txt', '当前原文🦊');
      final trash = await add(store, '回收', '/synthetic/trash.txt', '回收站原文');
      await versions(store, old, current);
      final shelf = ShelfRepository(
        store,
        Directory('D:/codex-toolchains/temp/bandu'),
      );
      await shelf.trash(trash, true);
      await store.customStatement('INSERT INTO idea_drafts VALUES(?,?)', [
        'unattached-synthetic',
        '公共未关联草稿',
      ]);
      final reader = LibraryContentUsageReader(store), all = await reader.all();
      expect(all.categories['正文']!['保留旧版'], utf8.encode('旧原文').length);
      expect(all.categories['正文']!['书架当前原文'], utf8.encode('当前原文🦊').length);
      expect(all.categories['正文']!['回收站'], utf8.encode('回收站原文').length);
      expect(
        all.categories['灵感与历史']!['全库公共记录'],
        greaterThanOrEqualTo(utf8.encode('公共未关联草稿').length),
      );
      final bookBytes = (await Future.wait(
        [old, current, trash].map(reader.book),
      )).fold<int>(0, (n, row) => n + row.values.fold(0, (a, b) => a + b));
      expect(all.total, bookBytes + all.scopeBytes('全库公共记录'));
      await shelf.trash(current, true);
      // A retained legacy row may carry an old flag; logical trash ownership
      // follows its family's current head, as the actual shelf does.
      await store.customStatement(
        'UPDATE book_library SET trashed=0 WHERE book_id=?',
        [old],
      );
      final recycled = await reader.all();
      expect(recycled.total, all.total);
      expect(recycled.categories['正文']!['保留旧版'], 0);
      expect(
        recycled.categories['正文']!['回收站'],
        all.categories['正文']!.values.fold(0, (a, b) => a + b),
      );
    } finally {
      await store.close();
    }
  });

  test(
    'physical files reconcile once across current/old/trash sharing and managed backup inside maintenance',
    () => fixture((root, store, current) async {
      final original = (await store.books()).single.path;
      final old = await add(store, '共享旧版', original, '共享原文');
      await versions(store, old, current);
      final trash = await add(store, '共享回收站', original, '共享原文');
      final shelf = ShelfRepository(store, root);
      await shelf.trash(trash, true);
      Future<int> source(String name, String body) async {
        final file = await File('${root.path}/originals/$name.txt')
            .writeAsString(body);
        return add(store, name, file.path, body);
      }

      final onlyOld = await source('only-old', '仅旧版文件'),
          head = await source('head', '另一个当前文件');
      await versions(store, onlyOld, head);
      await store.customStatement(
        'UPDATE book_library SET trashed=1 WHERE book_id=?',
        [onlyOld],
      );
      final onlyTrash = await source('only-trash', '仅回收站文件');
      await shelf.trash(onlyTrash, true);
      final cover = File('${root.path}/covers/1-123.png');
      await cover.parent.create();
      await cover.writeAsBytes([1, 2, 3]);
      for (final id in [current, old, trash]) {
        await shelf.cover(id, '1-123.png');
      }
      final backup = File('${root.path}/.maintenance/run/library.bandu');
      await backup.parent.create(recursive: true);
      await backup.writeAsString('managed-backup');
      await File('${backup.parent.path}/scratch').writeAsString('tmp');
      final paths = await LibraryContentUsageReader(store).sources(root);
      expect(paths.sharedOriginalPaths, 1);
      final usage = await libraryDiskUsage(
        root,
        root,
        sourceCategories: paths.categories,
      );
      expect(usage['当前原文（含共享）'], utf8.encode('银狐沿河行走。另一个当前文件').length);
      expect(usage['仅旧版原文'], utf8.encode('仅旧版文件').length);
      expect(usage['仅回收站原文'], utf8.encode('仅回收站文件').length);
      expect(usage['书籍封面'], 3);
      expect(usage['托管本地备份包'], 'managed-backup'.length);
      expect(usage['临时文件'], 3);
      var actual = 0;
      await for (final file in root.list(recursive: true, followLinks: false)) {
        if (file is File) actual += await file.length();
      }
      expect(usage.values.fold(0, (a, b) => a + b), actual);
    }),
  );

  test(
    'Windows Unicode case aliases keep current priority and count a shared family original once',
    () => fixture((root, store, current) async {
      final initial = (await store.books()).single.path;
      final source = await File(initial)
          .rename('${root.path}/originals/Café.txt');
      await store.customStatement('UPDATE books SET path=? WHERE id=?', [
        source.path.toUpperCase(),
        current,
      ]);
      const body = '银狐沿河行走。';
      final old = await add(store, 'Unicode旧版', source.path, body);
      final trash = await add(
        store,
        'Unicode回收站',
        source.path.toLowerCase(),
        body,
      );
      await ShelfRepository(store, root).trash(trash, true);
      final storage = BookStorage(store, root);
      expect((await storage.usage(current)).sharedFiles, await source.length());
      await versions(store, old, current);
      final family = await storage.familyUsage(current);
      expect(family.exclusiveFiles, 0);
      expect(family.sharedFiles, await source.length());
      final paths = await LibraryContentUsageReader(store).sources(root);
      expect(paths.categories.length, 1);
      expect(paths.categories.values.single, '当前原文（含共享）');
      expect(paths.sharedOriginalPaths, 1);
      final physical = await libraryDiskUsage(
        root,
        root,
        sourceCategories: paths.categories,
      );
      expect(physical['当前原文（含共享）'], await source.length());
      expect(physical['仅旧版原文'], 0);
      expect(physical['仅回收站原文'], 0);
    }),
    skip: !Platform.isWindows,
  );

  test(
    'Windows case variants of one shared original remain shared and count once for a family',
    () => fixture((root, store, current) async {
      final path = (await store.books()).single.path;
      final old = await add(store, '大小写同文件', path.toUpperCase(), '旧版原文');
      final storage = BookStorage(store, root);
      expect(
        (await storage.usage(current)).sharedFiles,
        await File(path).length(),
      );
      await versions(store, old, current);
      final family = await storage.familyUsage(current);
      expect(family.sharedFiles, 0);
      expect(family.exclusiveFiles, await File(path).length());
      final paths = await LibraryContentUsageReader(store).sources(root);
      expect(paths.categories.length, 1);
      expect(paths.sharedOriginalPaths, 1);
    }),
    skip: !Platform.isWindows,
  );
}
