import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/core/read_scope.dart';
import 'package:bandu_reader/core/ingest_worker.dart';
import 'package:bandu_reader/core/source_fingerprint.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/library_backup.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/schema_version.dart';
import 'package:bandu_reader/data/shelf_repository.dart';
import 'package:bandu_reader/ideas/repository.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart' as sql;

import 'helpers/legacy_schema.dart';

void main() {
  late Directory root;
  late ReaderStore store;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('bandu-book-versions-');
    await Directory('${root.path}/originals').create();
    store = ReaderStore(File('${root.path}/reader.sqlite'));
  });
  tearDown(() async {
    await store.close();
    await root.delete(recursive: true);
  });
  Future<int> book(String text, {String title = '同一本书'}) async {
    final file = File(
      '${root.path}/originals/${DateTime.now().microsecondsSinceEpoch}.txt',
    );
    final bytes = utf8.encode(text);
    await file.writeAsBytes(bytes);
    final id = await store.addBook(title, file.path);
    await store.addBlocks(id, [TextBlock(0, 0, text)]);
    await store.setState(id, 'ready');
    await store.saveOriginalFingerprint(
      id,
      '同一本书.txt',
      'txt',
      SourceFingerprint(sha256.convert(bytes).toString(), bytes.length),
    );
    return id;
  }

  Future<void> noOrphans() async => expect(
    await store.customSelect('PRAGMA foreign_key_check').get(),
    isEmpty,
  );

  test('one shelf cover represents the family; trash, restore and purge include retained versions', () async {
    final old = await book('第一版原文'), next = await book('第二版原文');
    final unrelated = await book('另一本书', title: '另一书');
    final shelf = ShelfRepository(store, root);
    final oldPath = (await shelf.byId(old))!.book.path;
    final nextPath = (await shelf.byId(next))!.book.path;
    await store.publishSourceVersion(await store.sourceUpdateTarget(old), next);
    expect((await shelf.page()).books.map((b) => b.book.id).toSet(), {
      next,
      unrelated,
    });
    expect(await shelf.byId(old), isNotNull);
    await expectLater(shelf.purge(old), throwsStateError);
    await shelf.trash(old, true);
    expect((await shelf.byId(next))!.trashed, true);
    expect((await shelf.page(trash: true)).books.map((b) => b.book.id), [next]);
    expect((await shelf.page()).books.single.book.id, unrelated);
    await shelf.trash(next, false);
    expect((await shelf.byId(old))!.trashed, false);
    await shelf.trash(next, true);
    await shelf.purge(next);
    expect(await shelf.byId(old), isNull);
    expect(await shelf.byId(next), isNull);
    expect(await File(oldPath).exists(), false);
    expect(await File(nextPath).exists(), false);
    expect(await shelf.byId(unrelated), isNotNull);
    await noOrphans();
  });

  test('permanent deletion drains large version families in bounded cleanup batches', () async {
    var current = await book('原文版本 1');
    for (var revision = 2; revision <= 41; revision++) {
      final next = await book('原文版本 $revision');
      await store.publishSourceVersion(
        await store.sourceUpdateTarget(current),
        next,
      );
      current = next;
    }
    final shelf = ShelfRepository(store, root);
    expect((await shelf.page()).total, 1);
    await shelf.trash(current, true);
    await shelf.purge(current);
    expect((await shelf.page(trash: true)).total, 0);
    expect(await Directory('${root.path}/originals').list().toList(), isEmpty);
    expect(
      await store.customSelect('SELECT * FROM file_cleanup').get(),
      isEmpty,
    );
    expect(
      await store.customSelect('SELECT * FROM book_families').get(),
      isEmpty,
    );
    await noOrphans();
  });

  test('publication preserves old canonical quotes, AI and ideas under their original source ID', () async {
    final old = await book('银狐在桥边等待。'), next = await book('序言。银狐在桥边等待。');
    final source = await store.selection(old, 0, 2);
    await store.saveQuote(source);
    await store.markRead(old, [const SourceRange(0, 5)]);
    await store.saveReadingState(
      old,
      const ReadingState(offset: 4, fontSize: 26),
    );
    final ai = AiRepository(store);
    const profile = ApiProfile(
      id: 'offline',
      name: '合成配置',
      baseUrl: 'https://example.invalid/v1',
      model: 'synthetic',
    );
    const settings = CompanionSettings(
      profileId: 'offline',
      strict: true,
      prompt: '关注动物',
    );
    await ai.saveProfile(profile);
    await ai.saveSettings(old, settings);
    final answer = await ai.create(source, profile, settings);
    await ai.save(answer.update(content: '旧版解释原稿', status: 'complete'));
    final ideas = IdeaRepository(store);
    final note = await ideas.add(
      old,
      '我的原始点子',
      ['动物'],
      explanationId: answer.id,
      excerpt: '旧版解释原稿',
    );
    await store.customStatement('INSERT INTO reading_options VALUES(?,?)', [
      old,
      jsonEncode({
        'importEncoding': 'old-codec',
        'font': 'serif',
        'textFilters': [],
        'experience': {'panelSide': 'left'},
        'comicAnchor': {'page': 7},
        'graphViewport': {'offset': 0, 'end': 5},
        'graphPageEnd': 5,
      }),
    ]);
    await store.customStatement('INSERT INTO reading_options VALUES(?,?)', [
      next,
      jsonEncode({'importEncoding': 'new-codec'}),
    ]);
    await ShelfRepository(
      store,
      root,
    ).edit(old, title: '自定义书名', group: '收藏', tags: ['狐狸']);
    final originalFingerprint = await store.originalFingerprint(old);
    final target = await store.sourceUpdateTarget(old);
    final published = await store.publishSourceVersion(target, next);
    expect(published.revision, 2);
    expect(published.familyId, target.version.familyId);
    expect(published.parentBookId, old);
    expect(published.isCurrent, true);
    expect((await store.bookVersion(old)).isCurrent, false);
    expect((await store.quotes(old)).single.text, '银狐');
    expect((await store.selection(old, 0, 8)).text, '银狐在桥边等待。');
    expect((await ai.byId(answer.id))!.source.bookId, old);
    expect((await ai.byId(answer.id))!.content, '旧版解释原稿');
    expect((await ideas.byId(note.id))!.bookId, old);
    expect((await store.readStatistics(old)).units, 5);
    expect((await store.readStatistics(next)).units, 0);
    expect(await store.quotes(next), isEmpty);
    expect((await store.readingState(next)).offset, 0);
    expect((await store.readingState(next)).fontSize, 26);
    expect((await ai.settings(next)).prompt, '关注动物');
    final options = jsonDecode(
      (await store
              .customSelect(
                'SELECT config FROM reading_options WHERE book_id=$next',
              )
              .getSingle())
          .read<String>('config'),
    ) as Map;
    expect(options['importEncoding'], 'new-codec');
    expect(options['font'], 'serif');
    expect(options.containsKey('comicAnchor'), false);
    expect(options.containsKey('graphViewport'), false);
    expect(options.containsKey('graphPageEnd'), false);
    final shelf = (await ShelfRepository(store, root).byId(next))!;
    expect(shelf.book.title, '自定义书名');
    expect(shelf.group, '收藏');
    expect(shelf.tags, ['狐狸']);
    expect(
      (await store.originalFingerprint(old))!.fingerprint,
      originalFingerprint!.fingerprint,
    );
    expect((await store.usageTotals()).attempts, 0);
    await noOrphans();
  });

  test('stale target and cancellation roll back publication without rebinding either new source', () async {
    final old = await book('第一版'), a = await book('第二版'), b = await book('第三版');
    final target = await store.sourceUpdateTarget(old);
    var checks = 0;
    await expectLater(
      store.publishSourceVersion(target, a, cancelled: () => ++checks >= 2),
      throwsA(isA<ImportCancelled>()),
    );
    expect((await store.bookVersion(old)).isCurrent, true);
    expect((await store.bookVersion(a)).revision, 1);
    await store.publishSourceVersion(target, a);
    await expectLater(store.publishSourceVersion(target, b), throwsStateError);
    expect((await store.bookVersion(a)).isCurrent, true);
    expect((await store.bookVersion(b)).revision, 1);
    await noOrphans();
  });

  test('identical content, incomplete source, malformed settings and unsafe cover never publish', () async {
    final old = await book('原文'),
        identical = await book('原文'),
        next = await book('新原文');
    final target = await store.sourceUpdateTarget(old);
    await expectLater(
      store.publishSourceVersion(target, identical),
      throwsStateError,
    );
    await store.setState(next, 'failed');
    await expectLater(
      store.publishSourceVersion(target, next),
      throwsStateError,
    );
    await store.setState(next, 'ready');
    await expectLater(
      store.publishSourceVersion(target, next, cover: '../bad.png'),
      throwsArgumentError,
    );
    await store.customStatement('INSERT INTO reading_options VALUES(?,?)', [
      old,
      'broken-json',
    ]);
    await expectLater(
      store.publishSourceVersion(target, next),
      throwsFormatException,
    );
    expect((await store.bookVersion(old)).isCurrent, true);
    expect((await store.bookVersion(next)).revision, 1);
    await noOrphans();
  });

  test('version history is paged and rejects publishing an already attached branch', () async {
    final first = await book('版本一');
    var current = first;
    for (var n = 0; n < 6; n++) {
      final next = await book('版本 ${n + 2}');
      await store.publishSourceVersion(
        await store.sourceUpdateTarget(current),
        next,
      );
      current = next;
    }
    final page = await store.bookVersionPage(first, limit: 3);
    expect(page.map((v) => v.revision), [7, 6, 5]);
    expect(
      (await store.bookVersionPage(
        first,
        beforeRevision: page.last.revision,
        limit: 3,
      )).map((v) => v.revision),
      [4, 3, 2],
    );
    await expectLater(
      store.publishSourceVersion(
        await store.sourceUpdateTarget(current),
        first,
      ),
      throwsStateError,
    );
    await expectLater(
      store.bookVersionPage(first, limit: 101),
      throwsArgumentError,
    );
    await noOrphans();
  });

  test('schema27 upgrade creates separate families without changing old source or progress', () async {
    final a = await book('甲乙丙'), b = await book('丁戊己');
    await store.saveReadingState(
      a,
      const ReadingState(offset: 1, fontSize: 25),
    );
    await store.close();
    final db = sql.sqlite3.open('${root.path}/reader.sqlite');
    removeFutureFixtureTables(db, 27);
    db.execute('PRAGMA user_version=27');
    db.close();
    store = ReaderStore(File('${root.path}/reader.sqlite'));
    expect(
      (await store.customSelect('PRAGMA user_version').getSingle())
          .data
          .values
          .single,
      readerSchemaVersion,
    );
    expect(
      (await store.bookVersion(a)).familyId,
      isNot((await store.bookVersion(b)).familyId),
    );
    expect((await store.readingState(a)).offset, 1);
    expect((await store.readingState(a)).fontSize, 25);
    expect((await store.selection(a, 0, 3)).text, '甲乙丙');
    await noOrphans();
  });

  test(
    'portable backup retains all full source versions and current pointer',
    () async {
      final a = await book('原书甲乙丙'), b = await book('更新原书甲乙丙');
      await store.saveQuote(await store.selection(a, 0, 2));
      await store.publishSourceVersion(await store.sourceUpdateTarget(a), b);
      final service = LibraryBackup(store, root, root);
      final archive = await service.create(Directory('${root.path}/backup'));
      final preview = await service.inspect(archive);
      final restored = ReaderStore(File('${preview.directory}/reader.sqlite'));
      try {
        expect((await restored.bookVersion(a)).currentBookId, b);
        expect((await restored.bookVersionPage(b)).map((v) => v.bookId), [
          b,
          a,
        ]);
        expect((await restored.quotes(a)).single.text, '原书');
        for (final entry in await restored.books()) {
          expect(await File(entry.path).exists(), true);
        }
        expect((await restored.selection(a, 0, 5)).text, '原书甲乙丙');
      } finally {
        await restored.close();
      }
    },
  );

  test(
    'backup refuses a non-current family head or a parent from another family',
    () async {
      final old = await book('旧原文'),
          next = await book('新原文'),
          other = await book('另一书');
      await store.publishSourceVersion(
        await store.sourceUpdateTarget(old),
        next,
      );
      final info = await store.bookVersion(next);
      final service = LibraryBackup(store, root, root);
      await store.customStatement(
        'UPDATE book_families SET current_book_id=? WHERE id=?',
        [old, info.familyId],
      );
      await expectLater(
        service.create(Directory('${root.path}/bad-head')),
        throwsFormatException,
      );
      await store.customStatement(
        'UPDATE book_families SET current_book_id=? WHERE id=?',
        [next, info.familyId],
      );
      await store.customStatement(
        'UPDATE book_versions SET parent_book_id=? WHERE book_id=?',
        [other, next],
      );
      await expectLater(
        service.create(Directory('${root.path}/bad-parent')),
        throwsFormatException,
      );
      expect(
        await File((await ShelfRepository(store, root).byId(old))!.book.path)
            .exists(),
        true,
      );
      expect((await store.selection(old, 0, 3)).text, '旧原文');
    },
  );
}
