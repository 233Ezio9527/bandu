import 'dart:io';

import 'helpers/legacy_schema.dart';

import 'package:bandu_reader/core/read_scope.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/migration_snapshot.dart';
import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/ai/session.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:drift/native.dart';
import 'package:sqlite3/sqlite3.dart';

import 'ai_repository_test.dart' show MemoryVault;
import 'conversation_test.dart' show DelayedVault, ImmediateRequest;

void main() {
  testWidgets(
    'dwell requires two stable seconds and cancels when hidden or moved',
    (tester) async {
      final saved = <List<SourceRange>>[];
      final tracker = StableReadTracker(saved.add);
      tracker.update([const SourceRange(0, 20)]);
      await tester.pump(const Duration(milliseconds: 1999));
      expect(saved, isEmpty);
      tracker.update([const SourceRange(100, 120)]);
      await tester.pump(const Duration(seconds: 1));
      tracker.update([const SourceRange(100, 120)], active: false);
      await tester.pump(const Duration(seconds: 3));
      expect(saved, isEmpty);
      tracker.update([const SourceRange(100, 120)]);
      await tester.pump(const Duration(seconds: 1));
      tracker.update([const SourceRange(100, 120)]); // unrelated AI rebuild
      await tester.pump(const Duration(seconds: 1));
      expect(saved.single, [const SourceRange(100, 120)]);
      tracker.dispose();
    },
  );

  test('read intervals merge without filling skipped chapters; current/history policies differ', () async {
    final store = ReaderStore.forTest(NativeDatabase.memory());
    addTearDown(store.close);
    final book = await store.addBook('范围', '/a.txt');
    await store.addBlocks(book, [TextBlock(0, 0, '文' * 10000)]);
    await store.markRead(book, [
      const SourceRange(0, 100),
      const SourceRange(8000, 8100),
    ]);
    await store.markRead(book, [
      const SourceRange(100, 150),
      const SourceRange(8050, 8150),
    ]);
    expect(await store.readRanges(book, 0, 10000), [
      const SourceRange(0, 150),
      const SourceRange(8000, 8150),
    ]);
    await store.recordReached(book, 9000);
    await store.recordReached(book, 200);
    expect(await store.farthestReached(book), 9000);
    Future<bool> permits(int a, int b, {bool history = false}) =>
        store.permitsSource(
          book,
          SourceRange(a, b),
          visible: [const SourceRange(200, 250)],
          position: 200,
          historical: history,
        );
    expect(await permits(0, 150), true);
    expect(await permits(200, 250), true); // not yet dwelled, still visible
    expect(await permits(140, 210), false); // unread gap
    expect(await permits(8000, 8100), false);
    expect(await permits(8000, 8100, history: true), true);
    expect(await permits(500, 600, history: true), false);
    expect(await permits(150, 8001, history: true), false);
    expect(
      await store.readRanges(await store.addBook('另一本', '/b.txt'), 0, 10000),
      isEmpty,
    );
    await expectLater(
      store.markRead(book, [const SourceRange(9999, 10001)]),
      throwsArgumentError,
    );
  });

  test('schema 6 snapshot migrates with old anchors, history and draft preserved; no inferred reads', () async {
    final temp = Directory.systemTemp.createTempSync('bandu-v6-');
    addTearDown(() => temp.deleteSync(recursive: true));
    final path = '${temp.path}/old.sqlite';
    var store = ReaderStore(File(path));
    final book = await store.addBook('旧书', '/old.txt');
    await store.addBlocks(book, [const TextBlock(0, 0, '旧版的正文。')]);
    await store.saveReadingState(book, const ReadingState(offset: 5));
    await store.saveQuote(await store.selection(book, 1, 4));
    const profile = ApiProfile(
      id: 'a',
      name: '接口',
      baseUrl: 'https://example.com',
      model: 'm',
    );
    var repository = AiRepository(store);
    await repository.saveProfile(profile);
    final root = await repository.create(
      await store.selection(book, 0, 6),
      profile,
      const CompanionSettings(),
    );
    await repository.save(root.update(content: '**旧回答**', status: 'complete'));
    await repository.saveDraft(root.topic, '旧草稿');
    await store.close();
    final old = sqlite3.open(path);
    try {
      removeFutureFixtureTables(old, 6);
      old.execute('DROP INDEX IF EXISTS epub_image_offset');
      old.execute('DROP TABLE recall_fts');
      old.execute('DROP TABLE recall_chunks');
      old.execute('DROP TABLE recall_state');
      old.execute('DROP TABLE read_ranges');
      old.execute('DROP TABLE reading_extent');
      old.execute('DROP TABLE reading_marks');
      old.execute('DROP TABLE reading_visits');
      old.execute('DROP TABLE rule_templates');
      old.execute('DROP TABLE chapter_undo');
      old.execute('DROP TABLE chapter_undo_meta');
      old.execute('PRAGMA user_version=6');
    } finally {
      old.close();
    }
    final backup = await snapshotBeforeUpgrade(path);
    expect(backup, isNotNull);
    store = ReaderStore(File(path));
    repository = AiRepository(store);
    expect((await store.readingState(book)).offset, 5);
    expect((await store.quotes(book)).single.text, '版的正');
    expect((await repository.byId(root.id))!.content, '**旧回答**');
    expect(await repository.draft(root.topic), '旧草稿');
    expect(await store.readRanges(book, 0, 100), isEmpty);
    expect(await store.farthestReached(book), 0);
    expect((await repository.settings(book)).historicalRead, false);
    await store.close();
  });

  test('new async scope is rechecked after credential wait, before any root request', () async {
    final store = ReaderStore.forTest(NativeDatabase.memory());
    addTearDown(store.close);
    final book = await store.addBook('短文', '/a.txt');
    await store.addBlocks(book, [const TextBlock(0, 0, '独立的测试正文。')]);
    final source = await store.selection(book, 0, 5);
    final repository = AiRepository(store);
    const profile = ApiProfile(
      id: 'a',
      name: '接口',
      baseUrl: 'https://example.com',
      model: 'm',
      isDefault: true,
    );
    await repository.saveProfile(profile);
    final settings = await repository.settings(book);
    final vault = DelayedVault();
    var allowed = true, sent = 0;
    final session = CompanionSession(
      repository,
      vault,
      scopeCheck: (_, _) async => allowed,
      requestFactory: () => ImmediateRequest((_) => sent++),
    );
    final attempt = session.explain(source, settings);
    final rejected = expectLater(attempt, throwsStateError);
    await vault.ready.future;
    allowed = false;
    vault.release.complete('synthetic-key');
    await rejected;
    expect(sent, 0);
    expect(await repository.history(book), isEmpty);
    session.dispose();
  });

  test('read scope permits old-topic follow-up without reselecting but blocks a gap', () async {
    final store = ReaderStore.forTest(NativeDatabase.memory());
    addTearDown(store.close);
    final book = await store.addBook('短文', '/a.txt');
    await store.addBlocks(book, [TextBlock(0, 0, '文' * 1000)]);
    final source = await store.selection(book, 10, 30);
    final repository = AiRepository(store);
    const profile = ApiProfile(
      id: 'a',
      name: '接口',
      baseUrl: 'https://example.com',
      model: 'm',
      isDefault: true,
    );
    await repository.saveProfile(profile);
    final settings = await repository.settings(book);
    final root = await repository.create(source, profile, settings);
    await repository.save(root.update(content: '原回答', status: 'complete'));
    await store.markRead(book, [const SourceRange(0, 40)]);
    final vault = MemoryVault()..values['a'] = 'synthetic-key';
    var sent = 0;
    final session = CompanionSession(
      repository,
      vault,
      scopeCheck: (s, settings) => store.permitsSource(
        s.bookId,
        SourceRange(s.start, s.end),
        visible: [const SourceRange(500, 550)],
        position: 500,
        historical: settings.historicalRead,
      ),
      requestFactory: () => ImmediateRequest((_) => sent++),
    );
    await session.followUp(root, '继续解释');
    for (
      var i = 0;
      i < 50 && (session.busy || session.queued.isNotEmpty);
      i++
    ) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(sent, 1);
    final unknown = await repository.create(
      await store.selection(book, 100, 120),
      profile,
      settings,
    );
    await repository.save(unknown.update(content: '旧历史', status: 'complete'));
    await expectLater(session.followUp(unknown, '继续'), throwsStateError);
    expect(sent, 1);
    session.dispose();
  });
}
