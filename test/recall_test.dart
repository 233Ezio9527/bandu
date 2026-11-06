import 'dart:convert';
import 'dart:io';

import 'helpers/legacy_schema.dart';

import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/ai/session.dart';
import 'package:bandu_reader/core/recall.dart';
import 'package:bandu_reader/core/read_scope.dart';
import 'package:bandu_reader/core/epub_presentation.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/migration_snapshot.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart';

import 'ai_repository_test.dart' show MemoryVault;
import 'conversation_test.dart' show ImmediateRequest, DelayedVault, until;

void main() {
  test('CJK names, English words and query operators are literal tokens; segments preserve graphemes', () {
    expect(
      recallTerms('林舟是谁？Silver-Fox "OR"'),
      containsAll(['林舟', 'silver', 'fox', 'or']),
    );
    expect(recallTerms('林舟' * 500, limit: 24).length, lessThanOrEqualTo(24));
    final text = '狐狸👩‍🔬在桥边。' * 300;
    final pieces = recallSegments(1, 100, text).toList();
    expect(pieces.length, greaterThan(2));
    for (final s in pieces) {
      expect(s.text, text.substring(s.start - 100, s.end - 100));
      expect(s.text.length, lessThanOrEqualTo(512));
      expect(s.text.contains('\uFFFD'), false);
      expect(s.text.startsWith('\u200d'), false);
    }
  });

  group('read-only index', () {
    late ReaderStore store;
    late int book;
    late String a, b;
    setUp(() async {
      store = ReaderStore.forTest(NativeDatabase.memory());
      book = await store.addBook('原创书', '/a.txt');
      a = '林舟把钥匙交给银狐。\n\n${'风穿过树叶。' * 30}未读结局的秘密钥匙。';
      b = '林舟在后方章节遇见了新的银狐。${'后方记录。' * 40}';
      await store.addBlocks(book, [
        TextBlock(0, 0, a),
        TextBlock(1, a.length, b),
      ]);
    });
    tearDown(() => store.close());
    test('manual marks cannot index hidden EPUB image alt text or permit it in strict requests', () async {
      final epub = await store.addBook('图文', '/book.epub');
      const body = '林舟走过桥边。\n\n[图片：幕后结局剧透]\n\n银狐仍在桥边。';
      await store.addBlocks(epub, [const TextBlock(0, 0, body)]);
      final a = body.indexOf('[图片'), z = body.indexOf(']') + 1;
      await store.addPresentation(epub, [
        EpubRun(a, z, const EpubStyle(), image: 'a.png'),
      ]);
      await store.markRead(epub, [SourceRange(0, body.length)]);
      expect(
        await store.searchRecall(
          RecallAccess(bookId: epub, position: body.length, historical: true),
          '幕后 结局 剧透',
        ),
        isEmpty,
      );
      final found = await store.searchRecall(
        RecallAccess(bookId: epub, position: body.length, historical: true),
        '林舟 银狐',
      );
      expect(found, isNotEmpty);
      expect(found.every((s) => s.end <= a || s.start >= z), true);
      expect(
        await store.permitsSource(
          epub,
          SourceRange(0, body.length),
          visible: [SourceRange(0, body.length)],
          position: body.length,
          historical: true,
        ),
        false,
      );
    });
    test('partial reads exclude unread tail, skipped gap, later-read and other books', () async {
      await store.markRead(book, [
        const SourceRange(0, 100),
        SourceRange(a.length, a.length + b.length),
      ]);
      final other = await store.addBook('别的书', '/b.txt');
      await store.addBlocks(other, [const TextBlock(0, 0, '林舟有别的书的秘密。')]);
      await store.markRead(other, [const SourceRange(0, 10)]);
      final current = await store.searchRecall(
        RecallAccess(bookId: book, position: 120, historical: false),
        '林舟 银狐',
      );
      expect(current, isNotEmpty);
      expect(current.every((s) => s.end <= 100 && s.bookId == book), true);
      expect(current.map((s) => s.text).join(), isNot(contains('未读结局')));
      final history = await store.searchRecall(
        RecallAccess(bookId: book, position: 120, historical: true),
        '林舟 银狐',
      );
      expect(history.any((s) => s.start >= a.length), true);
      expect(history.every((s) => s.end <= 100 || s.start >= a.length), true);
      expect(
        await store.searchRecall(
          RecallAccess(bookId: book, position: 120, historical: false),
          '" OR " NEAR * :',
        ),
        isEmpty,
      );
    });
    test('extending a range replaces old index entries, and clearing removes only this book', () async {
      await store.markRead(book, [const SourceRange(0, 40)]);
      await store.markRead(book, [const SourceRange(40, 100)]);
      final rows = await store.searchRecall(
        RecallAccess(bookId: book, position: 101, historical: false),
        '林舟',
      );
      expect(rows.length, 1);
      expect(rows.single.end, 100);
      final other = await store.addBook('另一书', '/other.txt');
      await store.addBlocks(other, [const TextBlock(0, 0, '林舟在另一书。')]);
      await store.markRead(other, [const SourceRange(0, 7)]);
      await store.clearRead(book);
      expect((await store.readStatistics(book)).units, 0);
      expect(
        await store.searchRecall(
          RecallAccess(bookId: book, position: 200, historical: true),
          '林舟',
        ),
        isEmpty,
      );
      expect(
        await store.searchRecall(
          RecallAccess(bookId: other, position: 200, historical: true),
          '林舟',
        ),
        isNotEmpty,
      );
    });
    test(
      'legacy reads backfill only their blocks and remain canonical',
      () async {
        await store.customStatement('INSERT INTO read_ranges VALUES(?,?,?)', [
          book,
          a.length,
          a.length + b.length,
        ]);
        final found = await store.searchRecall(
          RecallAccess(bookId: book, position: a.length, historical: true),
          '林舟',
        );
        expect(found, isNotEmpty);
        for (final source in found) {
          expect(
            (await store.selection(book, source.start, source.end)).text,
            source.text,
          );
          expect(source.start, greaterThanOrEqualTo(a.length));
        }
        final indexed = await store
            .customSelect(
              'SELECT DISTINCT ordinal FROM recall_chunks WHERE book_id=$book',
            )
            .get();
        expect(indexed.map((r) => r.read<int>('ordinal')), [1]);
      },
    );
    test('large manual mark is cheap, index can pause and resume at a committed cursor', () async {
      final huge = await store.addBook('大书', '/huge.txt');
      final body = '林舟与银狐。' * 600;
      await store.addBlocks(
        huge,
        List.generate(24, (i) => TextBlock(i, i * body.length, body)),
      );
      await store.markRead(huge, [SourceRange(0, body.length * 24)]);
      expect(
        (await store
                .customSelect(
                  'SELECT COUNT(*) AS n FROM recall_chunks WHERE book_id=$huge',
                )
                .getSingle())
            .read<int>('n'),
        0,
      );
      var checks = 0;
      await expectLater(
        store.ensureRecallIndex(huge, cancelled: () => ++checks > 1),
        throwsStateError,
      );
      final progress = await store
          .customSelect(
            'SELECT next_offset,complete FROM recall_state WHERE book_id=$huge',
          )
          .getSingle();
      expect(
        progress.read<int>('next_offset'),
        inExclusiveRange(0, body.length * 24),
      );
      expect(progress.read<int>('complete'), 0);
      await store.ensureRecallIndex(huge);
      expect(
        (await store
                .customSelect(
                  'SELECT complete FROM recall_state WHERE book_id=$huge',
                )
                .getSingle())
            .read<int>('complete'),
        1,
      );
      expect(
        (await store.searchRecall(
          RecallAccess(
            bookId: huge,
            position: body.length * 24,
            historical: false,
          ),
          '银狐',
        )).length,
        lessThanOrEqualTo(20),
      );
    });
  });

  test('schema 7 upgrade preserves read ranges, drafts, history and original anchors', () async {
    final temp = Directory.systemTemp.createTempSync('bandu-v7-recall-');
    addTearDown(() => temp.deleteSync(recursive: true));
    final path = '${temp.path}/reader.sqlite';
    var store = ReaderStore(File(path));
    final book = await store.addBook('旧书', '/old.txt');
    await store.addBlocks(book, [const TextBlock(0, 0, '林舟把钥匙交给银狐。')]);
    await store.markRead(book, [const SourceRange(0, 10)]);
    var repository = AiRepository(store);
    const profile = ApiProfile(
      id: 'a',
      name: '测试',
      baseUrl: 'https://example.com',
      model: 'm',
    );
    final old = await repository.create(
      await store.selection(book, 0, 3),
      profile,
      const CompanionSettings(),
    );
    await repository.save(old.update(content: '**旧解释**', status: 'complete'));
    await repository.saveDraft(old.topic, '旧草稿');
    await store.close();
    final raw = sqlite3.open(path);
    try {
      removeFutureFixtureTables(raw, 7);
      raw.execute('DROP INDEX IF EXISTS epub_image_offset');
      raw.execute('DROP TABLE recall_fts');
      raw.execute('DROP TABLE recall_chunks');
      raw.execute('DROP TABLE recall_state');
      raw.execute('DROP TABLE reading_marks');
      raw.execute('DROP TABLE reading_visits');
      raw.execute('DROP TABLE rule_templates');
      raw.execute('DROP TABLE chapter_undo');
      raw.execute('DROP TABLE chapter_undo_meta');
      raw.execute('PRAGMA user_version=7');
    } finally {
      raw.close();
    }
    expect(await snapshotBeforeUpgrade(path), isNotNull);
    store = ReaderStore(File(path));
    repository = AiRepository(store);
    expect((await store.readStatistics(book)).units, 10);
    expect((await repository.byId(old.id))!.content, '**旧解释**');
    expect(await repository.draft(old.topic), '旧草稿');
    expect(
      await store.searchRecall(
        RecallAccess(bookId: book, position: 10, historical: false),
        '银狐',
      ),
      isNotEmpty,
    );
    await store.close();
  });

  group('request provenance', () {
    late ReaderStore store;
    late AiRepository repository;
    late SourceSelection source, recalled;
    late MemoryVault vault;
    late CompanionSettings settings;
    const profile = ApiProfile(
      id: 'a',
      name: '测试',
      baseUrl: 'https://example.com',
      model: 'm',
      isDefault: true,
    );
    setUp(() async {
      store = ReaderStore.forTest(NativeDatabase.memory());
      repository = AiRepository(store);
      final book = await store.addBook('书', '/a.txt');
      await store.addBlocks(book, [
        const TextBlock(0, 0, '林舟在桥边。银狐保管旧钥匙。如今他再次经过桥边。'),
      ]);
      source = await store.selection(book, 14, 23);
      recalled = await store.selection(book, 0, 14);
      await repository.saveProfile(profile);
      settings = await repository.settings(book);
      vault = MemoryVault()..values['a'] = 'synthetic-key';
    });
    tearDown(() => store.close());
    test('one request carries bounded recall, saves exact evidence and keeps old versions', () async {
      final sent = <List<Map<String, String>>>[];
      final session = CompanionSession(
        repository,
        vault,
        scopeCheck: (_, _) async => true,
        recallSearch: (_, _, _, _) async => RecallResults([recalled]),
        requestFactory: () => ImmediateRequest(sent.add),
      );
      await session.explain(source, settings, recallQuery: '银狐');
      final root = session.current!;
      expect(root.recallSources.single.text, recalled.text);
      expect(jsonEncode(sent.single), contains('银狐保管旧钥匙'));
      expect((await repository.byId(root.id))!.recallQuery, '银狐');
      await session.explain(source, settings, parentId: root.id);
      expect((await repository.byId(root.id))!.content, root.content);
      expect(session.current!.parentId, root.id);
      session.dispose();
    });
    test(
      'disabled recall sends no additional source and performs no search',
      () async {
        var searches = 0;
        final sent = <List<Map<String, String>>>[];
        final disabled = settings.copyWith(recall: false);
        await repository.saveSettings(source.bookId, disabled);
        final session = CompanionSession(
          repository,
          vault,
          scopeCheck: (_, _) async => true,
          recallSearch: (_, _, _, _) async {
            searches++;
            return RecallResults([recalled]);
          },
          requestFactory: () => ImmediateRequest(sent.add),
        );
        await session.explain(source, disabled);
        expect(searches, 0);
        expect(jsonEncode(sent), isNot(contains('银狐保管旧钥匙')));
        session.dispose();
      },
    );
    test('old answers cannot indirectly leak now-disallowed evidence through descendants', () async {
      final sent = <List<Map<String, String>>>[];
      var allowed = true;
      var firstSearch = true;
      final session = CompanionSession(
        repository,
        vault,
        scopeCheck: (s, _) async => s.start == source.start || allowed,
        recallSearch: (_, _, _, _) async {
          final refs = firstSearch ? [recalled] : <SourceSelection>[];
          firstSearch = false;
          return RecallResults(refs);
        },
        requestFactory: () => ImmediateRequest(sent.add),
      );
      await session.explain(source, settings);
      final root = session.current!;
      await session.followUp(root, '继续');
      await until(() => !session.busy && session.queued.isEmpty);
      final reply = session.current!;
      expect(reply.recallSources, isEmpty);
      expect(reply.contextIds, contains(root.id));
      allowed = false;
      await expectLater(session.followUp(reply, '再解释'), throwsStateError);
      expect(sent.length, 2);
      session.dispose();
    });
    test('range revision change during preflight prevents sending mixed-snapshot sources', () async {
      var revision = 0, checks = 0, sent = 0;
      final session = CompanionSession(
        repository,
        vault,
        scopeRevision: () => revision,
        scopeCheck: (s, _) async {
          if (s.start == recalled.start && ++checks == 1) revision++;
          return true;
        },
        recallSearch: (_, _, _, _) async => RecallResults([recalled]),
        requestFactory: () => ImmediateRequest((_) => sent++),
      );
      await session.explain(source, settings);
      expect(sent, 0);
      expect(session.current!.status, 'failed');
      expect(session.current!.error, contains('范围已变化'));
      session.dispose();
    });
    test('switching the read policy during credential wait blocks recalled context before API', () async {
      final delayed = DelayedVault();
      var sent = 0;
      final session = CompanionSession(
        repository,
        delayed,
        scopeCheck: (_, _) async => true,
        recallSearch: (_, _, _, _) async => RecallResults([recalled]),
        requestFactory: () => ImmediateRequest((_) => sent++),
      );
      final task = session.explain(source, settings);
      await delayed.ready.future;
      await repository.saveSettings(
        source.bookId,
        const CompanionSettings(profileId: 'a', historicalRead: true),
      );
      delayed.release.complete('synthetic-key');
      await task;
      expect(sent, 0);
      expect(session.current!.status, 'failed');
      session.dispose();
    });
  });
}
