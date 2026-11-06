import 'dart:io';

import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

const _profile = ApiProfile(
  id: 'test',
  name: '离线测试',
  baseUrl: 'https://example.com',
  model: 'test',
);

void main() {
  test('successful overlapping history uses a union, excludes unsuccessful and other tasks', () async {
    final store = ReaderStore.forTest(NativeDatabase.memory());
    try {
      final repo = AiRepository(store);
      final book = await store.addBook('书', 'source.txt');
      final other = await store.addBook('另一本书', 'other.txt');
      for (final id in [book, other]) {
        await store.addBlocks(id, [TextBlock(0, 0, '字' * 500)]);
      }
      Future<void> record(
        int a,
        int z,
        String status, {
        int? owner,
        bool chat = false,
        String question = '',
      }) async {
        final row = await repo.create(
          await store.selection(owner ?? book, a, z),
          _profile,
          const CompanionSettings(strict: false, recall: false),
          status: status,
          wholeBookChat: chat,
          question: question,
        );
        await repo.save(row.update(content: '离线结果'));
      }

      await record(0, 60, 'complete');
      await record(40, 100, 'complete');
      await record(
        20,
        80,
        'complete',
      ); // Nested and duplicate coordinates count once.
      await record(0, 60, 'complete');
      await record(130, 150, 'limited');
      for (final status in [
        'failed',
        'paused',
        'stopped',
        'queued',
        'running',
      ]) {
        await record(100, 130, status);
      }
      await record(100, 130, 'complete', chat: true, question: '整书聊天');
      await record(100, 130, 'complete', question: '追问');
      await record(100, 130, 'complete', owner: other);
      expect(await repo.unexplainedUnits(book, 0, 150), 30);
      expect(await repo.unexplainedUnits(book, 25, 75), 0);
      expect(await repo.unexplainedUnits(book, 70, 130), 30);
      expect(await repo.unexplainedUnits(book, 150, 200), 50);
      expect(await repo.unexplainedUnits(other, 0, 150), 120);
      // A new repository and changed prompts/models still refer to the same
      // immutable source identity, not the old in-memory dwell cache.
      await repo.saveSettings(book, const CompanionSettings(prompt: '更换提示词'));
      expect(await AiRepository(store).unexplainedUnits(book, 0, 150), 30);
    } finally {
      await store.close();
    }
  });

  test('completed source credit survives database close/reopen and manual body cleanup', () async {
    // The test's owned database is retained as evidence; no deletion workaround.
    final root = await Directory.systemTemp.createTemp(
      'bandu-auto-history-v058-',
    );
    final file = File('${root.path}/reader.sqlite');
    var store = ReaderStore(file);
    final book = await store.addBook('书', 'source.txt');
    await store.addBlocks(book, [
      const TextBlock(0, 0, '独立数据库重新打开后仍然不能自动重复解释。'),
    ]);
    final repo = AiRepository(store);
    final row = await repo.create(
      await store.selection(book, 0, 10),
      _profile,
      const CompanionSettings(strict: false, recall: false),
    );
    await repo.save(row.update(content: '已完成的解释', status: 'complete'));
    await store.close();
    store = ReaderStore(file);
    try {
      expect(await AiRepository(store).unexplainedUnits(book, 0, 10), 0);
      // Cleanup retains the completed identity. Removing the payload must not
      // silently create a new automatic paid request.
      await store.customStatement(
        'UPDATE ai_explanations SET content=? WHERE id=?',
        ['', row.id],
      );
      expect(await AiRepository(store).unexplainedUnits(book, 0, 10), 0);
      expect(await AiRepository(store).unexplainedUnits(book, 10, 15), 5);
    } finally {
      await store.close();
    }
  });
}
