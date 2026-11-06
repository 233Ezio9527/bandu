import 'dart:io';

import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/library_backup.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/restore_usage.dart';
import 'package:bandu_reader/data/selective_restore.dart';
import 'package:bandu_reader/data/shelf_repository.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart';

void main() {
  late Directory fixture, localRoot, incomingRoot;
  late ReaderStore local, incoming;
  var sequence = 0;
  setUp(() async {
    fixture = await Directory.systemTemp.createTemp('bandu-selective-usage-');
    localRoot = await Directory('${fixture.path}/local').create();
    incomingRoot = await Directory('${fixture.path}/incoming').create();
    local = ReaderStore(File('${localRoot.path}/reader.sqlite'));
    incoming = ReaderStore(File('${incomingRoot.path}/reader.sqlite'));
  });
  tearDown(() async {
    await local.close();
    await incoming.close();
    await fixture.delete(recursive: true);
  });
  Future<int> book(ReaderStore store, Directory root, String title) async {
    final file = File('${root.path}/originals/${sequence++}.txt');
    await file.parent.create(recursive: true);
    await file.writeAsString('$title原文');
    final id = await store.addBook(title, file.path);
    await store.addBlocks(id, [TextBlock(0, 0, '$title原文')]);
    await store.setState(id, 'ready');
    await store.bookVersion(id);
    return id;
  }

  Future<int> usage(
    ReaderStore store,
    int owner,
    String call, {
    String model = 'm',
  }) async {
    final id = await store.beginUsageAttempt(
      bookId: owner,
      callId: call,
      attempt: 1,
      task: 'analysis',
      profileId: 'p',
      profileName: '接口',
      model: model,
      inputBytes: 20,
      messageCount: 2,
      outputLimit: 64,
    );
    await store.updateUsageAttempt(
      id,
      outputBytes: 10,
      reportedTotal: 30,
      reportedInput: 10,
      reportedOutput: 20,
      state: 'complete',
    );
    return id;
  }

  Future<File> archive(ReaderStore store, Directory root) => LibraryBackup(
    store,
    root,
    root,
  ).create(Directory('${root.path}/export-${sequence++}'));
  Future<BackupPreview> inspect(File file, ReaderStore store, Directory root) =>
      LibraryBackup(store, root, localRoot).inspect(file);
  Future<int> family(ReaderStore store, int id) async =>
      (await store.bookVersion(id)).familyId;
  RestoreDecision copy(int family) =>
      RestoreDecision(familyId: family, action: RestoreAction.copy);

  test('same raw archive re-inspected for repeated copies keeps global history once', () async {
    await book(local, localRoot, '本机');
    final sourceBook = await book(incoming, incomingRoot, '备份');
    await usage(incoming, sourceBook, 'same-original-request');
    final original = await archive(incoming, incomingRoot);
    final service = SelectiveRestore(local, localRoot, localRoot);
    final firstPreview = await inspect(original, local, localRoot);
    final firstReview = await service.review(firstPreview, [
      copy(await family(incoming, sourceBook)),
    ]);
    expect(firstReview.blockers, isEmpty);
    final firstMerged = await service.prepare(firstPreview, firstReview);
    final firstRoot = Directory(firstMerged.directory);
    final firstStore = ReaderStore(File('${firstRoot.path}/reader.sqlite'));
    try {
      final secondPreview = await inspect(original, firstStore, firstRoot);
      expect(secondPreview.directory, isNot(firstPreview.directory));
      final second = SelectiveRestore(firstStore, firstRoot, localRoot);
      final secondReview = await second.review(secondPreview, [
        copy(await family(incoming, sourceBook)),
      ]);
      expect(secondReview.blockers, isEmpty);
      expect(secondReview.backupDigest, isNot(firstReview.backupDigest));
      final merged = await second.prepare(secondPreview, secondReview);
      final restored = ReaderStore(File('${merged.directory}/reader.sqlite'));
      try {
        final books = await restored
            .customSelect("SELECT id FROM books WHERE title='备份' ORDER BY id")
            .get();
        expect(books.length, 2);
        expect((await restored.usageTotals()).attempts, 1);
        expect((await restored.usageTotals()).reportedTokens, 30);
        final positions = <int>[];
        for (final b in books) {
          final id = b.read<int>('id');
          expect((await restored.usageTotals(bookId: id)).reportedTokens, 30);
          positions.add((await restored.usageAttempts(bookId: id)).single.id);
        }
        expect(positions[1], greaterThan(positions[0]));
        expect(
          await local.customSelect('SELECT * FROM ai_usage_attempts').get(),
          isEmpty,
        );
      } finally {
        await restored.close();
      }
    } finally {
      await firstStore.close();
    }
  });

  test('imported interface cannot replace local default while historical snapshots keep original defaults', () async {
    await book(local, localRoot, '本机');
    final sourceBook = await book(incoming, incomingRoot, '备份');
    const profile = ApiProfile(
      id: 'same-profile',
      name: '接口',
      baseUrl: 'https://example.invalid',
      model: 'synthetic',
      isDefault: true,
    );
    final localAi = AiRepository(local), sourceAi = AiRepository(incoming);
    await localAi.saveProfile(profile);
    await sourceAi.saveProfile(profile);
    final settings = await sourceAi.settings(sourceBook);
    final historical = await sourceAi.create(
      await incoming.selection(sourceBook, 0, 3),
      profile,
      settings,
    );
    await sourceAi.save(historical.update(content: '历史输出', status: 'complete'));
    final preview = await inspect(
      await archive(incoming, incomingRoot),
      local,
      localRoot,
    );
    final service = SelectiveRestore(local, localRoot, localRoot);
    final review = await service.review(preview, [
      copy(await family(incoming, sourceBook)),
    ]);
    expect(review.blockers, isEmpty);
    final merged = await service.prepare(preview, review);
    final result = ReaderStore(File('${merged.directory}/reader.sqlite'));
    try {
      final ai = AiRepository(result), profiles = await ai.profiles();
      expect(profiles.where((p) => p.isDefault).map((p) => p.id), [
        'same-profile',
      ]);
      final copied =
          (await result
                  .customSelect("SELECT id FROM books WHERE title='备份'")
                  .get())
              .single
              .read<int>('id');
      expect((await ai.settings(copied)).profileId, isNot('same-profile'));
      final explanation =
          (await result.customSelect('SELECT id FROM ai_explanations').get())
              .single
              .read<int>('id');
      expect((await ai.byId(explanation))!.profile.isDefault, true);
      final future = await book(result, Directory(merged.directory), '以后新书');
      expect((await ai.settings(future)).profileId, 'same-profile');
    } finally {
      await result.close();
    }
  });

  test(
    'different exports of the same original call reuse proven request identity',
    () async {
      final sourceBook = await book(incoming, incomingRoot, '来源');
      await usage(incoming, sourceBook, 'one-call-two-exports');
      final firstArchive = await archive(incoming, incomingRoot);
      final service = SelectiveRestore(local, localRoot, localRoot);
      final first = await inspect(firstArchive, local, localRoot);
      final merged = await service.prepare(
        first,
        await service.review(first, [copy(await family(incoming, sourceBook))]),
      );
      final currentRoot = Directory(merged.directory),
          current = ReaderStore(File('${merged.directory}/reader.sqlite'));
      try {
        await incoming.customStatement(
          "UPDATE books SET title='来源新标题' WHERE id=?",
          [sourceBook],
        );
        final secondArchive = await archive(incoming, incomingRoot);
        final second = await inspect(secondArchive, current, currentRoot);
        expect(
          second.metadata['archiveSha256'],
          isNot(first.metadata['archiveSha256']),
        );
        final next = SelectiveRestore(current, currentRoot, localRoot);
        final review = await next.review(second, [
          copy(await family(incoming, sourceBook)),
        ]);
        expect(review.blockers, isEmpty);
        final prepared = await next.prepare(second, review);
        final result = ReaderStore(File('${prepared.directory}/reader.sqlite'));
        try {
          expect((await result.usageTotals()).attempts, 1);
        } finally {
          await result.close();
        }
      } finally {
        await current.close();
      }
    },
  );

  test('restoring only an alias book carries ledger evidence without its unselected owner', () async {
    final canonicalBook = await book(incoming, incomingRoot, '未选原主书');
    final aliasBook = await book(incoming, incomingRoot, '只选副本');
    final id = await usage(incoming, canonicalBook, 'shared');
    final db = sqlite3.open('${incomingRoot.path}/reader.sqlite');
    try {
      RestoreUsageLedger(db)
          .addOwnerLink(id, ownerUsageId: 101, bookId: aliasBook);
    } finally {
      db.close();
    }
    final source = await archive(incoming, incomingRoot);
    final preview = await inspect(source, local, localRoot);
    final service = SelectiveRestore(local, localRoot, localRoot);
    final review = await service.review(preview, [
      copy(await family(incoming, aliasBook)),
    ]);
    expect(review.blockers, isEmpty);
    expect(review.selectedBooks, 1);
    final merged = await service.prepare(preview, review);
    final restored = ReaderStore(File('${merged.directory}/reader.sqlite'));
    try {
      final books = await restored
          .customSelect('SELECT id,title FROM books')
          .get();
      expect(books.single.read<String>('title'), '只选副本');
      final owner = books.single.read<int>('id');
      expect((await restored.usageTotals()).attempts, 1);
      expect((await restored.usageTotals(bookId: owner)).reportedTokens, 30);
      expect(
        (await restored
                .customSelect('SELECT book_id FROM ai_usage_attempts')
                .get())
            .single
            .readNullable<int>('book_id'),
        isNull,
      );
      final exported = await archive(restored, Directory(merged.directory));
      final thirdRoot = await Directory('${fixture.path}/third').create();
      final third = ReaderStore(File('${thirdRoot.path}/reader.sqlite'));
      try {
        final thirdService = SelectiveRestore(third, thirdRoot, thirdRoot);
        final thirdPreview = await LibraryBackup(
          third,
          thirdRoot,
          thirdRoot,
        ).inspect(exported);
        final thirdCatalog = await thirdService.catalog(thirdPreview);
        final thirdReview = await thirdService.review(thirdPreview, [
          copy(thirdCatalog.incoming.single.id),
        ]);
        expect(thirdReview.blockers, isEmpty);
        final thirdMerged = await thirdService.prepare(
          thirdPreview,
          thirdReview,
        );
        final finalStore = ReaderStore(
          File('${thirdMerged.directory}/reader.sqlite'),
        );
        try {
          expect((await finalStore.usageTotals()).reportedTokens, 30);
          final lastBook =
              (await finalStore.customSelect('SELECT id FROM books').get())
                  .single
                  .read<int>('id');
          expect(
            (await finalStore.usageTotals(bookId: lastBook)).reportedTokens,
            30,
          );
        } finally {
          await finalStore.close();
        }
      } finally {
        await third.close();
      }
    } finally {
      await restored.close();
    }
  });

  test('replacing canonical owner preserves its unselected copied history and reuses usage', () async {
    final first = await book(local, localRoot, '被替换主书');
    final alias = await book(local, localRoot, '保留副本');
    final id = await usage(local, first, 'shared-original');
    final db = sqlite3.open('${localRoot.path}/reader.sqlite');
    try {
      RestoreUsageLedger(db).addOwnerLink(id, ownerUsageId: 101, bookId: alias);
    } finally {
      db.close();
    }
    final source = await archive(local, localRoot);
    final preview = await inspect(source, local, localRoot);
    final firstFamily = await family(local, first);
    final service = SelectiveRestore(local, localRoot, localRoot);
    final review = await service.review(preview, [
      RestoreDecision(
        familyId: firstFamily,
        action: RestoreAction.replace,
        targetFamilyId: firstFamily,
      ),
    ]);
    expect(review.blockers, isEmpty);
    final merged = await service.prepare(preview, review);
    final restored = ReaderStore(File('${merged.directory}/reader.sqlite'));
    try {
      expect((await restored.usageTotals()).attempts, 1);
      expect((await restored.usageTotals(bookId: alias)).reportedTokens, 30);
      final replaced =
          (await restored
                  .customSelect("SELECT id FROM books WHERE title='被替换主书'")
                  .get())
              .single
              .read<int>('id');
      expect(replaced, isNot(first));
      expect((await restored.usageTotals(bookId: replaced)).reportedTokens, 30);
      final shelf = ShelfRepository(restored, Directory(merged.directory));
      await shelf.trash(replaced, true);
      await shelf.purge(replaced);
      expect((await restored.usageTotals(bookId: alias)).reportedTokens, 30);
      expect((await restored.usageTotals()).attempts, 1);
      await shelf.trash(alias, true);
      await shelf.purge(alias);
      expect((await restored.usageTotals()).attempts, 0);
    } finally {
      await restored.close();
    }
  });

  test('provenance conflicts are shown during review before staging', () async {
    final existing = await book(local, localRoot, '本机'),
        sourceBook = await book(incoming, incomingRoot, '备份');
    await usage(local, existing, 'conflicting-call', model: 'different');
    await usage(incoming, sourceBook, 'conflicting-call');
    final preview = await inspect(
      await archive(incoming, incomingRoot),
      local,
      localRoot,
    );
    final service = SelectiveRestore(local, localRoot, localRoot);
    final review = await service.review(preview, [
      copy(await family(incoming, sourceBook)),
    ]);
    expect(review.canPrepare, false);
    expect(review.blockers.join(), contains('用量'));
    await expectLater(service.prepare(preview, review), throwsFormatException);
    expect((await local.usageTotals()).attempts, 1);
    expect((await local.usageAttempts()).single.model, 'different');
  });

  test('replacing only a copied alias does not remove the unselected canonical owner ledger', () async {
    final original = await book(local, localRoot, '保留原主书');
    final alias = await book(local, localRoot, '只替换副本');
    final canonical = await usage(local, original, 'retained-original-call');
    final db = sqlite3.open('${localRoot.path}/reader.sqlite');
    try {
      RestoreUsageLedger(db)
          .addOwnerLink(canonical, ownerUsageId: 101, bookId: alias);
    } finally {
      db.close();
    }
    final source = await book(incoming, incomingRoot, '新备份书');
    final preview = await inspect(
      await archive(incoming, incomingRoot),
      local,
      localRoot,
    );
    final service = SelectiveRestore(local, localRoot, localRoot);
    final review = await service.review(preview, [
      RestoreDecision(
        familyId: await family(incoming, source),
        action: RestoreAction.replace,
        targetFamilyId: await family(local, alias),
      ),
    ]);
    expect(review.blockers, isEmpty);
    final merged = await service.prepare(preview, review);
    final result = ReaderStore(File('${merged.directory}/reader.sqlite'));
    try {
      expect((await result.usageTotals()).attempts, 1);
      expect((await result.usageTotals(bookId: original)).reportedTokens, 30);
      expect(
        (await result.usageAttempts(bookId: original)).single.callId,
        'retained-original-call',
      );
      expect(
        await result.customSelect('SELECT * FROM restored_usage_links').get(),
        isEmpty,
      );
      expect(
        await result.customSelect('PRAGMA foreign_key_check').get(),
        isEmpty,
      );
    } finally {
      await result.close();
    }
  });

  test('alias report usage cutoff follows restored owner position rather than canonical row ID', () async {
    final canonical = await book(incoming, incomingRoot, '未选主书'),
        alias = await book(incoming, incomingRoot, '报告副本');
    final older = await usage(incoming, canonical, 'older'),
        newer = await usage(incoming, canonical, 'newer');
    final db = sqlite3.open('${incomingRoot.path}/reader.sqlite');
    late int report;
    try {
      db.execute(
        "INSERT INTO reports(book_id,revision,dependency,settings_json,focus,after_usage,status,created,updated) VALUES(?,0,'hash','{}','',101,'paused','now','now')",
        [alias],
      );
      report = db.lastInsertRowId;
      final ledger = RestoreUsageLedger(db);
      ledger.addOwnerLink(
        newer,
        ownerUsageId: 101,
        bookId: alias,
        reportId: report,
      );
      ledger.addOwnerLink(
        older,
        ownerUsageId: 102,
        bookId: alias,
        reportId: report,
      );
    } finally {
      db.close();
    }
    final preview = await inspect(
      await archive(incoming, incomingRoot),
      local,
      localRoot,
    );
    final service = SelectiveRestore(local, localRoot, localRoot);
    final review = await service.review(preview, [
      copy(await family(incoming, alias)),
    ]);
    expect(review.blockers, isEmpty);
    final merged = await service.prepare(preview, review);
    final restored = ReaderStore(File('${merged.directory}/reader.sqlite'));
    try {
      final row =
          (await restored
                  .customSelect('SELECT id,book_id,after_usage FROM reports')
                  .get())
              .single;
      expect(
        (await restored.usageTotals(
          bookId: row.read<int>('book_id'),
          filter: AiUsageFilter(
            reportId: row.read<int>('id'),
            afterId: row.read<int>('after_usage'),
          ),
        )).attempts,
        1,
      );
      expect(
        await restored.customSelect('PRAGMA foreign_key_check').get(),
        isEmpty,
      );
    } finally {
      await restored.close();
    }
  });
}
