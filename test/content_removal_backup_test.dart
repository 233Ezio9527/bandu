import 'dart:io';

import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/content_removal_schema.dart';
import 'package:bandu_reader/data/library_backup.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/ideas/repository.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart' as sqlite;

void main() {
  late Directory root;
  late ReaderStore store;
  late int book;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('bandu-removal-backup-');
    final original = File('${root.path}/originals/book.txt');
    await original.parent.create();
    await original.writeAsString('旧原文与个人点子');
    store = ReaderStore.forTest(NativeDatabase.memory());
    book = await store.addBook('合成书', original.path);
    await store.addBlocks(book, [const TextBlock(0, 0, '旧原文与个人点子')]);
    await store.setState(book, 'ready');
  });
  tearDown(() async {
    await store.close();
    if (root.parent.absolute.path != Directory.systemTemp.absolute.path ||
        !root.path.contains('bandu-removal-backup-')) {
      throw StateError('Unexpected fixture');
    }
    await root.delete(recursive: true);
  });

  test('backup carries data without triggers and restored ReaderStore reinstalls its trusted late-write guards', () async {
    final ai = AiRepository(store), notes = IdeaRepository(store);
    const profile = ApiProfile(
      id: 'offline',
      name: '离线',
      baseUrl: 'https://example.invalid',
      model: 'synthetic',
    );
    final origin = await ai.create(
      await store.selection(book, 0, 4),
      profile,
      const CompanionSettings(),
    );
    final note = await notes.add(
      book,
      '自己的想法',
      [],
      explanationId: origin.id,
      excerpt: '用户保留的片段',
    );
    await ai.save(origin.update(content: '', status: 'paused', error: '已手动清理'));
    await store.customStatement(
      'INSERT INTO removed_generated VALUES(?,?,?,?,?,?)',
      ['explanation', origin.id, book, 'a' * 64, 12, '2026-10-19'],
    );
    final backup = LibraryBackup(store, root, root);
    final file = await backup.create(Directory('${root.path}/work'));
    final preview = await backup.inspect(file);
    final restoredFile = File('${preview.directory}/reader.sqlite');
    final raw = sqlite.sqlite3.open(restoredFile.path);
    try {
      expect(
        raw.select(
          "SELECT name FROM sqlite_master WHERE type IN ('trigger','view')",
        ),
        isEmpty,
      );
    } finally {
      raw.close();
    }
    final restored = ReaderStore(restoredFile);
    try {
      expect(await restored.generatedRemoved('explanation', origin.id), true);
      final kept = (await IdeaRepository(restored).byId(note.id))!;
      expect(kept.body, '自己的想法');
      expect(kept.excerpt, '用户保留的片段');
      expect(
        (await restored
                .customSelect(
                  "SELECT name FROM sqlite_master WHERE type='trigger'",
                )
                .get())
            .length,
        contentRemovalTriggerNames.length,
      );
      await expectLater(
        restored.customStatement(
          'UPDATE ai_explanations SET content=? WHERE id=?',
          ['迟到的正文', origin.id],
        ),
        throwsA(
          predicate<Object>((error) => error.toString().contains('迟到写入')),
        ),
      );
      expect((await AiRepository(restored).byId(origin.id))!.content, isEmpty);
      expect((await restored.usageTotals()).attempts, 0);
    } finally {
      await restored.close();
    }
    // Snapshot stripping never removes the live library's guards.
    expect(
      (await store
              .customSelect(
                "SELECT name FROM sqlite_master WHERE type='trigger'",
              )
              .get())
          .length,
      contentRemovalTriggerNames.length,
    );
  });

  test('an unknown trigger in an archive is still rejected', () async {
    await store.customStatement(
      'CREATE TRIGGER foreign_rule AFTER UPDATE ON books BEGIN SELECT 1; END',
    );
    final backup = LibraryBackup(store, root, root);
    final file = await backup.create(Directory('${root.path}/work-foreign'));
    await expectLater(backup.inspect(file), throwsFormatException);
    expect(
      (await store
          .customSelect(
            "SELECT 1 FROM sqlite_master WHERE type='trigger' AND name='foreign_rule'",
          )
          .get()),
      hasLength(1),
    );
  });

  for (final corruption in ['owner', 'body', 'missing-row', 'metadata']) {
    test(
      'backup rejects forged $corruption cleanup state before changing the source',
      () async {
        final ai = AiRepository(store);
        const profile = ApiProfile(
          id: 'offline',
          name: '离线',
          baseUrl: 'https://example.invalid',
          model: 'synthetic',
        );
        final origin = await ai.create(
          await store.selection(book, 0, 4),
          profile,
          const CompanionSettings(),
        );
        final content = corruption == 'body' ? '尚未清理的正文' : '';
        await ai.save(
          origin.update(
            content: content,
            status: corruption == 'body' ? 'complete' : 'paused',
          ),
        );
        final other = await store.addBook(
          '另一来源',
          '${root.path}/originals/book.txt',
        );
        // Model a forged database. A legitimate transaction cannot create these
        // records because the trusted INSERT guard rejects them first.
        await store.customStatement('DROP TRIGGER removed_explanation_owner');
        if (corruption == 'metadata') {
          await store.customStatement('PRAGMA ignore_check_constraints=ON');
        }
        await store.customStatement(
          'INSERT INTO removed_generated VALUES(?,?,?,?,?,?)',
          [
            'explanation',
            corruption == 'missing-row' ? origin.id + 99 : origin.id,
            corruption == 'owner' ? other : book,
            'a' * 64,
            corruption == 'metadata' ? -1 : 12,
            '2026-10-19',
          ],
        );
        final backup = LibraryBackup(store, root, root);
        await expectLater(
          backup.create(Directory('${root.path}/invalid-$corruption')),
          throwsFormatException,
        );
        expect((await ai.byId(origin.id))!.content, content);
        expect((await store.selection(book, 0, 4)).text, '旧原文与');
        expect((await store.usageTotals()).attempts, 0);
      },
    );
  }
}
