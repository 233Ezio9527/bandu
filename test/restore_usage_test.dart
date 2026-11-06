@Timeout(Duration(minutes: 2))
library;

import 'dart:io';

import 'package:bandu_reader/ai/pricing.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/library_backup.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/restore_usage.dart';
import 'package:bandu_reader/data/schema_version.dart';
import 'package:bandu_reader/data/shelf_repository.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart';

void main() {
  late Directory root;
  late ReaderStore store;
  late Database db;
  late RestoreUsageLedger ledger;
  late int first, copy;
  final archive = 'a' * 64;
  final nextArchive = 'b' * 64;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('bandu-restore-usage-');
    store = ReaderStore(File('${root.path}/reader.sqlite'));
    first = await store.addBook('原书', '${root.path}/a.txt');
    copy = await store.addBook('副本', '${root.path}/b.txt');
    db = sqlite3.open('${root.path}/reader.sqlite')
      ..execute('PRAGMA foreign_keys=ON');
    ledger = RestoreUsageLedger(db);
  });
  tearDown(() async {
    db.close();
    await store.close();
    await root.delete(recursive: true);
  });

  Future<int> attempt(
    String call, {
    int? book,
    int? job,
    int? report,
    int tokens = 30,
  }) async {
    final id = await store.beginUsageAttempt(
      bookId: book ?? first,
      callId: call,
      attempt: 1,
      task: 'analysis',
      profileId: 'p',
      profileName: '接口',
      model: 'm',
      inputBytes: 20,
      messageCount: 2,
      outputLimit: 64,
      analysisJobId: job,
      reportId: report,
      pricing: const ApiPricing(
        model: 'm',
        currency: 'CNY',
        inputMicroPerMillion: 1000000,
        outputMicroPerMillion: 2000000,
      ),
    );
    await store.updateUsageAttempt(
      id,
      outputBytes: 10,
      reportedTotal: tokens,
      reportedInput: 10,
      reportedOutput: tokens - 10,
      state: 'complete',
    );
    return id;
  }

  Map<String, Object?> row(int id) => Map.of(
    db.select('SELECT * FROM ai_usage_attempts WHERE id=?', [id]).single,
  );

  int job(int book) {
    db.execute(
      '''INSERT INTO analysis_jobs(book_id,mode,status,units,revision,total_segments,focus,source_json,estimate_json,created,updated)
      VALUES(?,'full','paused',1,0,1,'','{}','{}','now','now')''',
      [book],
    );
    return db.lastInsertRowId;
  }

  int report(int book) {
    db.execute(
      '''INSERT INTO reports(book_id,revision,dependency,settings_json,focus,status,created,updated)
      VALUES(?,0,'hash','{}','','paused','now','now')''',
      [book],
    );
    return db.lastInsertRowId;
  }

  test('explicit copies share one global historical attempt and retain per-book history', () async {
    final id = await attempt('original-call');
    final original = row(id);
    expect(ledger.existingAttempt(archive, original), id);
    ledger.recordOrigin(archive, original, id);
    ledger.addOwnerLink(id, ownerUsageId: 101, bookId: copy);
    expect((await store.usageTotals()).attempts, 1);
    expect((await store.usageTotals()).reportedTokens, 30);
    expect((await store.usageTotals(bookId: first)).reportedTokens, 30);
    expect((await store.usageTotals(bookId: copy)).reportedTokens, 30);
    expect((await store.usageAttempts(bookId: copy)).single.id, 101);
    expect((await store.usageAttempts(bookId: copy)).single.bookId, copy);
    expect((await store.usageAttempts(bookId: copy)).single.bookTitle, '副本');
    expect((await store.usageCosts()).pricedAttempts, 1);
    expect((await store.usageCosts(bookId: copy)).pricedAttempts, 1);
    expect(await store.latestUsageId(bookId: copy), 101);
    expect(ledger.maxPosition, 101);
    validateRestoreUsage(db);
  });

  test('repeated archive imports and subsequent backup provenance reuse the same ledger row', () async {
    final id = await attempt('old-call');
    final original = row(id);
    db.execute('UPDATE ai_usage_attempts SET call_id=? WHERE id=?', [
      ledger.canonicalCallId(archive, 'old-call'),
      id,
    ]);
    ledger.recordOrigin(archive, original, id);
    expect(ledger.existingAttempt(archive, original), id);
    ledger.recordOrigin(archive, original, id);
    final incoming = sqlite3.openInMemory();
    try {
      incoming.execute(
        'CREATE TABLE restore_usage_origins(archive_sha256,source_call_id,source_attempt,attempt_id)',
      );
      incoming.execute('INSERT INTO restore_usage_origins VALUES(?,?,?,?)', [
        archive,
        'old-call',
        1,
        999,
      ]);
      final copied = {
        ...original,
        'id': 999,
        'call_id': 'new-archive-remapped-call',
      };
      expect(
        ledger.existingAttempt(nextArchive, copied, incoming: incoming),
        id,
      );
      ledger.recordOrigin(nextArchive, copied, id);
      expect((await store.usageTotals()).attempts, 1);
      expect(
        db.select('SELECT count(*) n FROM restore_usage_origins').single['n'],
        2,
      );
    } finally {
      incoming.close();
    }
  });

  test('owner-specific jobs, reports, cursors and pagination use restored positions', () async {
    final firstJob = job(first), nextJob = job(copy);
    final firstReport = report(first), nextReport = report(copy);
    final older = await attempt('older', job: firstJob, report: firstReport);
    final newer = await attempt('newer', job: firstJob, report: firstReport);
    ledger.addOwnerLink(
      newer,
      ownerUsageId: 101,
      bookId: copy,
      analysisJobId: nextJob,
      reportId: nextReport,
    );
    ledger.addOwnerLink(
      older,
      ownerUsageId: 102,
      bookId: copy,
      analysisJobId: nextJob,
      reportId: nextReport,
    );
    expect((await store.usageAttempts(bookId: copy)).map((r) => r.id), [
      102,
      101,
    ]);
    expect(
      (await store.usageAttempts(bookId: copy, before: 102)).single.id,
      101,
    );
    expect(
      (await store.usageTotals(
        bookId: copy,
        filter: const AiUsageFilter(afterId: 101),
      )).attempts,
      1,
    );
    expect(
      (await store.usageTotals(filter: AiUsageFilter(analysisJobId: nextJob)))
          .attempts,
      2,
    );
    expect(
      (await store.usageTotals(filter: AiUsageFilter(reportId: nextReport)))
          .attempts,
      2,
    );
    expect(
      (await store.usageTotals(filter: AiUsageFilter(reportId: firstReport)))
          .attempts,
      2,
    );
    expect(
      (await store.usageTotals(
        bookId: copy,
        filter: AiUsageFilter(reportId: firstReport),
      )).attempts,
      0,
    );
    expect(
      (await store.usageAttempts(filter: AiUsageFilter(reportId: nextReport)))
          .first
          .bookId,
      copy,
    );
    expect(
      (await store.usageCosts(filter: AiUsageFilter(reportId: nextReport)))
          .pricedAttempts,
      2,
    );
    validateRestoreUsage(db);
  });

  test(
    'new requests allocate beyond restored positions and retain global counts',
    () async {
      final id = await attempt('before');
      ledger.addOwnerLink(id, ownerUsageId: 500, bookId: copy);
      final next = await attempt('after', book: copy);
      expect(next, 501);
      expect((await store.usageTotals()).attempts, 2);
      expect((await store.usageTotals(bookId: copy)).attempts, 2);
      expect(
        (await store.usageTotals(
          bookId: copy,
          filter: const AiUsageFilter(afterId: 500),
        )).attempts,
        1,
      );
    },
  );

  test('newer provider evidence completes an interrupted snapshot without adding a request', () async {
    final id = await attempt('request');
    final complete = row(id);
    ledger.recordOrigin(archive, complete, id);
    db.execute(
      '''UPDATE ai_usage_attempts SET state='interrupted',output_bytes=0,
      reported_total=NULL,reported_input=NULL,reported_output=NULL WHERE id=?''',
      [id],
    );
    final interrupted = row(id);
    expect(ledger.existingAttempt(archive, complete), id);
    ledger.recordOrigin(archive, complete, id);
    expect(row(id)['state'], 'complete');
    expect(row(id)['reported_total'], 30);
    expect(row(id)['output_bytes'], 10);
    ledger.recordOrigin(archive, interrupted, id);
    expect(row(id)['state'], 'complete');
    expect(row(id)['reported_total'], 30);
    expect((await store.usageTotals()).attempts, 1);
  });

  test(
    'whole-version-family totals dedupe one shared canonical attempt',
    () async {
      final firstVersion = await store.bookVersion(first);
      final copiedVersion = await store.bookVersion(copy);
      db.execute('UPDATE book_families SET current_book_id=NULL WHERE id=?', [
        copiedVersion.familyId,
      ]);
      db.execute(
        'UPDATE book_versions SET family_id=?,revision=2,parent_book_id=? WHERE book_id=?',
        [firstVersion.familyId, first, copy],
      );
      db.execute('UPDATE book_families SET current_book_id=? WHERE id=?', [
        copy,
        firstVersion.familyId,
      ]);
      db.execute('DELETE FROM book_families WHERE id=?', [
        copiedVersion.familyId,
      ]);
      final id = await attempt('request');
      ledger.addOwnerLink(id, ownerUsageId: 101, bookId: first);
      ledger.addOwnerLink(id, ownerUsageId: 102, bookId: copy);
      final totals = await store.usageTotals(
        bookId: copy,
        filter: const AiUsageFilter(includeBookVersions: true),
      );
      expect(totals.attempts, 1);
      expect(totals.reportedTokens, 30);
      expect(
        (await store.usageAttempts(
          bookId: copy,
          filter: const AiUsageFilter(includeBookVersions: true),
        )).single.id,
        102,
      );
      expect(
        await store.latestUsageId(bookId: copy, includeBookVersions: true),
        102,
      );
    },
  );

  test('known provider count conflicts and changed source payload fail without overwrite', () async {
    final id = await attempt('request');
    final original = row(id);
    ledger.recordOrigin(archive, original, id);
    expect(
      () =>
          ledger.existingAttempt(archive, {...original, 'reported_total': 999}),
      throwsFormatException,
    );
    expect(
      () => ledger.existingAttempt(archive, {...original, 'model': 'other'}),
      throwsFormatException,
    );
    expect(row(id)['reported_total'], 30);
    expect(row(id)['model'], 'm');
  });

  test('shared history survives detached canonical owner without importing unselected book', () async {
    final id = await attempt('request');
    ledger.addOwnerLink(id, ownerUsageId: 101, bookId: copy);
    // Real purge detaches shared usage and removes the owned dependency graph
    // atomically. Raw DELETE would leave book-owned NO ACTION dependencies.
    final shelf = ShelfRepository(store, root);
    await shelf.trash(first, true);
    await shelf.purge(first);
    expect(await shelf.byId(first), isNull);
    expect((await shelf.byId(copy))!.book.id, copy);
    expect(row(id)['book_id'], isNull);
    expect((await store.usageTotals()).reportedTokens, 30);
    expect((await store.usageTotals(bookId: copy)).reportedTokens, 30);
    expect((await store.usageAttempts(bookId: copy)).single.bookId, copy);
    expect(db.select('PRAGMA foreign_key_check'), isEmpty);
    validateRestoreUsage(db);
  });

  test('unmatched jobs, duplicate owner mutation and position collisions are rejected', () async {
    final id = await attempt('request');
    final wrongJob = job(first);
    expect(
      () => ledger.addOwnerLink(
        id,
        ownerUsageId: 101,
        bookId: copy,
        analysisJobId: wrongJob,
      ),
      throwsFormatException,
    );
    final second = await attempt('second');
    expect(
      () => ledger.addOwnerLink(id, ownerUsageId: second, bookId: copy),
      throwsFormatException,
    );
    ledger.addOwnerLink(id, ownerUsageId: 101, bookId: copy);
    ledger.addOwnerLink(id, ownerUsageId: 102, bookId: copy);
    expect(
      db.select('SELECT count(*) n FROM restored_usage_links').single['n'],
      1,
    );
    final nextJob = job(copy);
    expect(
      () => ledger.addOwnerLink(
        id,
        ownerUsageId: 102,
        bookId: copy,
        analysisJobId: nextJob,
      ),
      throwsFormatException,
    );
  });

  test('purging the original preserves copied history until its last owner is purged', () async {
    final shelf = ShelfRepository(store, root);
    final originalJob = job(first), copiedJob = job(copy);
    final originalReport = report(first), copiedReport = report(copy);
    final id = await attempt(
      'shared',
      job: originalJob,
      report: originalReport,
    );
    ledger.recordOrigin(archive, row(id), id);
    ledger.addOwnerLink(
      id,
      ownerUsageId: 101,
      bookId: copy,
      analysisJobId: copiedJob,
      reportId: copiedReport,
    );
    await shelf.trash(first, true);
    await shelf.purge(first);
    expect((await store.usageTotals()).reportedTokens, 30);
    expect((await store.usageTotals(bookId: copy)).reportedTokens, 30);
    expect(
      (await store.usageTotals(filter: AiUsageFilter(analysisJobId: copiedJob)))
          .reportedTokens,
      30,
    );
    expect(row(id)['book_id'], isNull);
    expect(db.select('PRAGMA foreign_key_check'), isEmpty);
    await shelf.trash(copy, true);
    await shelf.purge(copy);
    expect((await store.usageTotals()).attempts, 0);
    expect(db.select('SELECT * FROM restored_usage_links'), isEmpty);
    expect(db.select('SELECT * FROM restore_usage_origins'), isEmpty);
  });

  test('complete backup preserves canonical usage, provenance and copied-owner positions', () async {
    for (final book in [first, copy]) {
      final file = File('${root.path}/originals/$book.txt');
      await file.parent.create(recursive: true);
      await file.writeAsString('原文');
      db.execute('UPDATE books SET path=? WHERE id=?', [file.path, book]);
      await store.addBlocks(book, [const TextBlock(0, 0, '原文')]);
      await store.setState(book, 'ready');
    }
    final id = await attempt('request');
    ledger.recordOrigin(archive, row(id), id);
    ledger.addOwnerLink(id, ownerUsageId: 101, bookId: copy);
    final backup = LibraryBackup(store, root, root);
    final file = await backup.create(Directory('${root.path}/backup'));
    final preview = await backup.inspect(file);
    final restored = ReaderStore(File('${preview.directory}/reader.sqlite'));
    try {
      expect((await restored.usageTotals()).attempts, 1);
      expect((await restored.usageTotals(bookId: copy)).reportedTokens, 30);
      expect((await restored.usageAttempts(bookId: copy)).single.id, 101);
      final restoredDb = sqlite3.open('${preview.directory}/reader.sqlite');
      try {
        final restoredLedger = RestoreUsageLedger(restoredDb);
        expect(restoredLedger.existingAttempt(archive, row(id)), id);
        validateRestoreUsage(restoredDb);
      } finally {
        restoredDb.close();
      }
    } finally {
      await restored.close();
    }
  });

  test('schema30 upgrades preserve original ledger while adding empty association tables', () async {
    final id = await attempt('request');
    final original = row(id);
    db.execute('DROP TABLE restore_usage_origins');
    db.execute('DROP TABLE restored_usage_links');
    db.execute('DROP INDEX library_type_order');
    db.execute('DROP INDEX library_recent_order');
    for (final column in ['author', 'content_type', 'last_read']) {
      db.execute('ALTER TABLE book_library DROP COLUMN $column');
    }
    db.execute('ALTER TABLE shelf_groups DROP COLUMN sort_key');
    expect(db.select('PRAGMA table_info(shelf_groups)').map((r) => r['name']), [
      'name',
    ]);
    final legacyColumns = db
        .select('PRAGMA table_info(book_library)')
        .map((r) => r['name']);
    expect(legacyColumns, isNot(contains('author')));
    expect(legacyColumns, isNot(contains('content_type')));
    expect(legacyColumns, isNot(contains('last_read')));
    expect(
      db.select(
        "SELECT name FROM sqlite_master WHERE name IN ('restore_usage_origins','restored_usage_links','library_type_order','library_recent_order')",
      ),
      isEmpty,
    );
    db.execute('PRAGMA user_version=30');
    await store.close();
    db.close();
    store = ReaderStore(File('${root.path}/reader.sqlite'));
    expect((await store.usageTotals()).attempts, 1);
    db = sqlite3.open('${root.path}/reader.sqlite');
    ledger = RestoreUsageLedger(db);
    expect(row(id), original);
    expect(
      db.select('PRAGMA user_version').single['user_version'],
      readerSchemaVersion,
    );
    expect(
      db.select('PRAGMA table_info(book_library)').map((r) => r['name']),
      containsAll(['author', 'content_type', 'last_read']),
    );
    expect(
      db.select('PRAGMA table_info(shelf_groups)').map((r) => r['name']),
      contains('sort_key'),
    );
    expect(db.select('SELECT * FROM restored_usage_links'), isEmpty);
    expect(db.select('SELECT * FROM restore_usage_origins'), isEmpty);
  });
}
