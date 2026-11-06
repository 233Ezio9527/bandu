import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/generated_cleanup.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/ideas/repository.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart' as sqlite;

void main() {
  late ReaderStore store;
  late AiRepository ai;
  late GeneratedCleanup cleanup;
  late int book, other;
  late List<AiExplanation> answers;
  const profile = ApiProfile(
    id: 'offline',
    name: '离线',
    baseUrl: 'https://example.invalid',
    model: 'synthetic',
  );
  setUp(() async {
    store = ReaderStore.forTest(NativeDatabase.memory());
    ai = AiRepository(store);
    cleanup = GeneratedCleanup(store);
    book = await store.addBook('甲书', '/synthetic-a.txt');
    other = await store.addBook('乙书', '/synthetic-b.txt');
    answers = [];
    for (final id in [book, other]) {
      await store.addBlocks(id, [const TextBlock(0, 0, '原文保留')]);
      for (var i = 0; i < 3; i++) {
        final row = await ai.create(
          await store.selection(id, 0, 4),
          profile,
          const CompanionSettings(),
        );
        final answer = row.update(content: '第$i条回答', status: 'complete');
        await ai.save(answer);
        answers.add(answer);
      }
    }
  });
  tearDown(() => store.close());

  test('keyset pages contain bounded metadata and remain scoped to the requested book', () async {
    final page = await cleanup.page(book, 'explanation', limit: 2);
    expect(page.entries.map((e) => e.id), [answers[2].id, answers[1].id]);
    expect(page.entries.every((e) => e.bookId == book), true);
    expect(page.hasMore, true);
    final next = await cleanup.page(
      book,
      'explanation',
      beforeId: page.entries.last.id,
      limit: 2,
    );
    expect(next.entries.map((e) => e.id), [answers.first.id]);
    expect(next.hasMore, false);
    expect(() => page.entries.clear(), throwsUnsupportedError);
    await expectLater(
      cleanup.inspect(other, 'explanation', answers.first.id),
      throwsStateError,
    );
    await expectLater(cleanup.page(book, 'unknown'), throwsArgumentError);
    await expectLater(
      cleanup.page(book, 'explanation', limit: 51),
      throwsArgumentError,
    );
  });

  test('multi-megabyte Unicode answers return exact byte counts and only a review signature', () async {
    final long = '文🦊' * 500000;
    await ai.save(answers.first.update(content: long));
    final before = await cleanup.revision();
    final snapshot = await cleanup.inspect(
      book,
      'explanation',
      answers.first.id,
    );
    expect(snapshot.entry.payloadBytes, 3500000);
    expect(snapshot.signature, matches(RegExp(r'^[0-9a-f]{64}$')));
    expect(snapshot.revision, before);
    expect(
      await cleanup.revision(),
      before,
      reason: 'Preview must not write a marker or modify content',
    );
    await cleanup.requireUnchanged(snapshot);
    final page = await cleanup.page(book, 'explanation');
    expect(page.entries.last.payloadBytes, utf8.encode(long).length);
    expect((await store.usageTotals()).attempts, 0);
  });

  test('same-length local rewrites and new user references invalidate the snapshot', () async {
    final snapshot = await cleanup.inspect(
      book,
      'explanation',
      answers.first.id,
    );
    final oldBytes = snapshot.entry.payloadBytes;
    await ai.save(answers.first.update(content: '另0条回答'));
    expect(
      (await cleanup.inspect(
        book,
        'explanation',
        answers.first.id,
      )).entry.payloadBytes,
      oldBytes,
    );
    await expectLater(cleanup.requireUnchanged(snapshot), throwsStateError);
    final next = await cleanup.inspect(book, 'explanation', answers.first.id);
    await IdeaRepository(store).add(
      book,
      '新增个人想法',
      [],
      explanationId: answers.first.id,
      excerpt: '保存的上下文',
    );
    await expectLater(cleanup.requireUnchanged(next), throwsStateError);
    expect((await ai.byId(answers.first.id))!.content, '另0条回答');
  });

  test('snapshots are bound to one service connection and cancellation or running work never changes data', () async {
    final snapshot = await cleanup.inspect(
      book,
      'explanation',
      answers.first.id,
    );
    await expectLater(
      GeneratedCleanup(store).requireUnchanged(snapshot),
      throwsStateError,
    );
    await expectLater(
      cleanup.inspect(
        book,
        'explanation',
        answers.first.id,
        cancelled: () => true,
      ),
      throwsStateError,
    );
    await ai.save(answers.first.update(status: 'running'));
    await expectLater(
      cleanup.inspect(book, 'explanation', answers.first.id),
      throwsStateError,
    );
    expect((await ai.byId(answers.first.id))!.content, answers.first.content);
  });

  test('DDL invalidates review even if no result body changes', () async {
    final snapshot = await cleanup.inspect(
      book,
      'explanation',
      answers.first.id,
    );
    await store.customStatement(
      'CREATE INDEX synthetic_review_index ON ideas(created)',
    );
    await expectLater(cleanup.requireUnchanged(snapshot), throwsStateError);
    expect((await ai.byId(answers.first.id))!.content, answers.first.content);
  });

  test('a committed same-length write on another connection invalidates file-backed review', () async {
    final root = await Directory.systemTemp.createTemp(
      'bandu-cleanup-revision-',
    );
    final file = File('${root.path}/reader.sqlite');
    final disk = ReaderStore(file);
    try {
      final id = await disk.addBook('磁盘书', '/synthetic.txt');
      await disk.addBlocks(id, [const TextBlock(0, 0, '保留原文')]);
      final repository = AiRepository(disk);
      final row = await repository.create(
        await disk.selection(id, 0, 4),
        profile,
        const CompanionSettings(),
      );
      await repository.save(row.update(content: '甲甲甲', status: 'complete'));
      final service = GeneratedCleanup(disk);
      final snapshot = await service.inspect(id, 'explanation', row.id);
      final raw = sqlite.sqlite3.open(file.path);
      try {
        raw.execute('UPDATE ai_explanations SET content=? WHERE id=?', [
          '乙乙乙',
          row.id,
        ]);
      } finally {
        raw.close();
      }
      final revision = await service.revision();
      expect(revision.totalChanges, snapshot.revision.totalChanges);
      expect(revision.dataVersion, isNot(snapshot.revision.dataVersion));
      await expectLater(service.requireUnchanged(snapshot), throwsStateError);
      expect((await repository.byId(row.id))!.content, '乙乙乙');
    } finally {
      await disk.close();
      if (root.parent.absolute.path != Directory.systemTemp.absolute.path ||
          !root.path.contains('bandu-cleanup-revision-')) {
        throw StateError('Unexpected fixture');
      }
      await root.delete(recursive: true);
    }
  });
}
