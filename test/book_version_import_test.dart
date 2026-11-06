import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/core/read_scope.dart';
import 'package:bandu_reader/data/book_import.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/shelf_repository.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Directory root, originals;
  late ReaderStore store;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('bandu-version-import-');
    originals = await Directory('${root.path}/originals').create();
    store = ReaderStore(File('${root.path}/reader.sqlite'));
  });
  tearDown(() async {
    await store.close();
    await root.delete(recursive: true);
  });
  Stream<List<int>> source(String text) => Stream.value(utf8.encode(text));
  Future<int> oldBook() async {
    final imported = await BookImportJob(
      store,
      originals,
    ).run('同名.txt', source('旧原文。'));
    expect(imported.status, BookImportStatus.imported);
    final id = imported.bookId!;
    await store.saveQuote(await store.selection(id, 0, 2));
    await store.markRead(id, [const SourceRange(0, 2)]);
    await store.saveReadingState(
      id,
      const ReadingState(offset: 1, fontSize: 25),
    );
    return id;
  }

  Future<String> path(int id) async =>
      (await ShelfRepository(store, root).byId(id))!.book.path;

  test('same-name update creates a new source version and leaves old references and bytes intact', () async {
    final old = await oldBook(), oldPath = await path(1);
    var pausedBeforeImport = 0;
    final result = await BookImportJob(store, originals).run(
      '同名.txt',
      source('序言。旧原文。'),
      reuseExisting: true,
      chooseSourceVersion: (candidates) async {
        expect(candidates.map((c) => c.book.id), [old]);
        return SourceImportDecision.update(old);
      },
      beforeSourceUpdate: (_) async {
        pausedBeforeImport++;
      },
    );
    expect(result.status, BookImportStatus.imported, reason: result.error);
    expect(result.updated, true);
    expect(result.previousBookId, old);
    expect(result.versionRevision, 2);
    expect(pausedBeforeImport, 1);
    expect(result.notice, contains('完整旧原文'));
    expect(await File(oldPath).readAsString(), '旧原文。');
    expect((await store.quotes(old)).single.text, '旧原');
    expect((await store.bookVersion(old)).currentBookId, result.bookId);
    expect((await store.readingState(result.bookId!)).offset, 0);
    expect((await store.readStatistics(result.bookId!)).units, 0);
    expect((await store.usageTotals()).attempts, 0);
  });

  test('separate choice keeps unrelated logical books and cancelled choice removes only its staged file', () async {
    final old = await oldBook();
    final separate = await BookImportJob(store, originals).run(
      '同名.txt',
      source('独立的新故事。'),
      reuseExisting: true,
      chooseSourceVersion: (_) async => const SourceImportDecision.separate(),
    );
    expect(separate.status, BookImportStatus.imported);
    expect(separate.updated, false);
    expect(
      (await store.bookVersion(old)).familyId,
      isNot((await store.bookVersion(separate.bookId!)).familyId),
    );
    final before = (await originals.list().toList()).map((f) => f.path).toSet();
    final cancelled = await BookImportJob(store, originals).run(
      '同名.txt',
      source('取消这个新文件。'),
      reuseExisting: true,
      chooseSourceVersion: (_) async => null,
    );
    expect(cancelled.status, BookImportStatus.skipped);
    expect(cancelled.bookId, isNull);
    expect(
      (await originals.list().toList()).map((f) => f.path).toSet(),
      before,
    );
    expect((await store.books()), hasLength(2));
  });

  test('an identical explicit update opens the current source without pausing work or creating a version', () async {
    final old = await oldBook();
    var pauses = 0;
    final result = await BookImportJob(store, originals).run(
      '同名.txt',
      source('旧原文。'),
      reuseExisting: true,
      updateBookId: old,
      beforeSourceUpdate: (_) async {
        pauses++;
      },
    );
    expect(result.status, BookImportStatus.existing);
    expect(result.bookId, old);
    expect(result.updated, false);
    expect(pauses, 0);
    expect((await store.bookVersionPage(old)), hasLength(1));
    expect((await store.readingState(old)).offset, 1);
  });

  test('explicitly reverting to retained bytes creates a new revision while ordinary duplication opens its old source', () async {
    final old = await oldBook();
    final updated = await BookImportJob(
      store,
      originals,
    ).run('同名.txt', source('新增的内容。'), updateBookId: old);
    expect(updated.status, BookImportStatus.imported);
    final duplicate = await BookImportJob(
      store,
      originals,
    ).run('同名.txt', source('旧原文。'), reuseExisting: true);
    expect(duplicate.status, BookImportStatus.existing);
    expect(duplicate.bookId, old);
    expect((await store.bookVersion(old)).currentBookId, updated.bookId);
    final reverted = await BookImportJob(store, originals).run(
      '同名.txt',
      source('旧原文。'),
      reuseExisting: true,
      updateBookId: updated.bookId,
    );
    expect(reverted.status, BookImportStatus.imported, reason: reverted.error);
    expect(reverted.versionRevision, 3);
    expect((await store.bookVersionPage(old)).map((v) => v.revision), [
      3,
      2,
      1,
    ]);
    expect((await store.quotes(old)).single.text, '旧原');
  });

  test('a changed managed original during import rejects publication and preserves old canonical identity', () async {
    final old = await oldBook(), oldPath = await path(1);
    final result = await BookImportJob(store, originals).run(
      '同名.txt',
      source('新的正文。'),
      updateBookId: old,
      beforeSourceUpdate: (_) async {
        await File(oldPath).writeAsString('被外部修改。');
      },
    );
    expect(result.status, BookImportStatus.failed);
    expect(result.error, contains('不一致'));
    expect((await store.bookVersion(old)).isCurrent, true);
    expect((await store.selection(old, 0, 4)).text, '旧原文。');
    expect((await store.bookVersion(result.bookId!)).revision, 1);
  });

  test(
    'cancelling verification before indexing leaves no new book or file',
    () async {
      final old = await oldBook(), job = BookImportJob(store, originals);
      final result = await job.run(
        '同名.txt',
        source('新原文。'),
        updateBookId: old,
        onSourceVerification: (_) {
          job.cancel();
        },
      );
      expect(result.status, BookImportStatus.paused);
      expect(result.bookId, isNull);
      expect((await originals.list().toList()), hasLength(1));
      expect((await store.books()), hasLength(1));
      expect((await store.bookVersion(old)).isCurrent, true);
    },
  );

  test('another published update invalidates an in-progress target instead of overwriting it', () async {
    final old = await oldBook();
    late BookImportResult winner;
    final result = await BookImportJob(store, originals).run(
      '同名.txt',
      source('稍后完成的更新。'),
      updateBookId: old,
      beforeSourceUpdate: (_) async {
        winner = await BookImportJob(
          store,
          originals,
        ).run('同名.txt', source('先完成的更新。'), updateBookId: old);
      },
    );
    expect(winner.status, BookImportStatus.imported);
    expect(result.status, BookImportStatus.failed);
    expect((await store.bookVersion(old)).currentBookId, winner.bookId);
    expect((await store.bookVersion(result.bookId!)).revision, 1);
    expect((await store.quotes(old)).single.text, '旧原');
    expect(await store.customSelect('PRAGMA foreign_key_check').get(), isEmpty);
  });
}
