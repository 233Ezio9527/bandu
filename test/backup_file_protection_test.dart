import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/library_backup.dart';
import 'package:bandu_reader/data/library_file_lease.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/selective_restore.dart';
import 'package:bandu_reader/data/shelf_repository.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

class _SnapshotGateStore extends ReaderStore {
  _SnapshotGateStore(super.file);
  final snapshotReady = Completer<void>();
  final continueSnapshot = Completer<void>();
  bool pauseSnapshot = false;
  bool failSnapshot = false;

  @override
  Future<void> customStatement(String statement, [List<dynamic>? args]) async {
    await super.customStatement(statement, args);
    if (pauseSnapshot && statement.startsWith('VACUUM INTO')) {
      snapshotReady.complete();
      await continueSnapshot.future;
      if (failSnapshot) throw StateError('synthetic snapshot failure');
    }
  }
}

Future<bool> _availableInIsolate(String root) => Isolate.run(() {
  final lease = tryLockLibraryFiles(Directory(root));
  final available = lease != null;
  lease?.close();
  return available;
});

void main() {
  late Directory root;
  late _SnapshotGateStore store;
  late LibraryBackup backup;
  late int book;
  late File original, cover;
  const text = '银狐在桥边等候旅人。';

  setUp(() async {
    root = await Directory.systemTemp.createTemp('bandu-backup-file-lease-');
    original = File(p.join(root.path, 'originals', '100.txt'));
    await original.parent.create();
    await original.writeAsString(text);
    store = _SnapshotGateStore(File(p.join(root.path, 'reader.sqlite')));
    book = await store.addBook('文件保护测试', original.path);
    await store.addBlocks(book, [const TextBlock(0, 0, text)]);
    await store.setState(book, 'ready');
    cover = File(p.join(root.path, 'covers', '$book-1.png'));
    await cover.parent.create();
    await File('test/fixtures/comics/page1.png').copy(cover.path);
    await ShelfRepository(store, root).cover(book, p.basename(cover.path));
    backup = LibraryBackup(store, root, root);
  });

  tearDown(() async {
    if (!store.continueSnapshot.isCompleted) store.continueSnapshot.complete();
    await store.close();
    if (!p.equals(
          root.parent.absolute.path,
          Directory.systemTemp.absolute.path,
        ) ||
        !p.basename(root.path).startsWith('bandu-backup-file-lease-')) {
      throw StateError('Unexpected backup file protection fixture');
    }
    await root.delete(recursive: true);
  });

  Directory work(String name) =>
      Directory(p.join(root.path, '.maintenance', name));

  test('a consistent backup keeps purged originals and covers until its worker finishes, across independent live connections', () async {
    final other = ReaderStore(File(p.join(root.path, 'reader.sqlite')));
    try {
      final shelf = ShelfRepository(other, root);
      final originalBytes = await original.readAsBytes();
      final coverBytes = await cover.readAsBytes();
      store.pauseSnapshot = true;
      final creating = backup.create(work('purge-race'));
      await store.snapshotReady.future.timeout(const Duration(seconds: 10));

      await shelf.trash(book, true);
      await shelf.purge(book);
      expect(await shelf.byId(book), isNull);
      expect(await original.readAsBytes(), originalBytes);
      expect(await cover.readAsBytes(), coverBytes);
      expect(
        await other.customSelect('SELECT name FROM file_cleanup').get(),
        isNotEmpty,
      );

      store.continueSnapshot.complete();
      final archive = await creating;
      final preview = await backup.inspect(archive);
      final restoredRoot = Directory(preview.directory);
      final restored = ReaderStore(
        File(p.join(restoredRoot.path, 'reader.sqlite')),
      );
      try {
        final restoredBook = (await ShelfRepository(
          restored,
          restoredRoot,
        ).byId(book))!;
        expect(restoredBook.trashed, false);
        expect(await File(restoredBook.book.path).readAsBytes(), originalBytes);
        expect(
          await File(p.join(restoredRoot.path, 'covers', restoredBook.cover))
              .readAsBytes(),
          coverBytes,
        );
        expect((await restored.selection(book, 0, text.length)).text, text);
        expect(
          await File(p.join(restoredRoot.path, 'library-files.sqlite'))
              .exists(),
          false,
        );
      } finally {
        await restored.close();
      }

      await shelf.cleanup();
      expect(await original.exists(), false);
      expect(await cover.exists(), false);
      expect(
        await other.customSelect('SELECT name FROM file_cleanup').get(),
        isEmpty,
      );
      expect(await archive.exists(), true);
    } finally {
      await other.close();
    }
  });

  test('replacing a live cover during backup keeps the frozen old cover and the new live cover', () async {
    final shelf = ShelfRepository(store, root);
    final next = File(p.join(root.path, 'covers', '$book-2.png'));
    await File('test/fixtures/comics/page2.png').copy(next.path);
    final oldBytes = await cover.readAsBytes();
    final newBytes = await next.readAsBytes();
    store.pauseSnapshot = true;
    final creating = backup.create(work('cover-race'));
    await store.snapshotReady.future.timeout(const Duration(seconds: 10));
    await shelf.cover(book, p.basename(next.path));
    await shelf.cleanup();
    expect(await cover.readAsBytes(), oldBytes);
    expect(await next.readAsBytes(), newBytes);
    store.continueSnapshot.complete();
    final preview = await backup.inspect(await creating);
    expect(
      await File(p.join(preview.directory, 'covers', p.basename(cover.path)))
          .readAsBytes(),
      oldBytes,
    );
    expect((await shelf.byId(book))!.cover, p.basename(next.path));
    await shelf.cleanup();
    expect(await cover.exists(), false);
    expect(await next.readAsBytes(), newBytes);
  });

  test('independent connections and isolates share a nonblocking lock; closing releases ownership without stale durable leases', () async {
    final lease = await lockLibraryFiles(root);
    try {
      expect(tryLockLibraryFiles(root), isNull);
      expect(await _availableInIsolate(root.path), false);
      if (Platform.isWindows) {
        expect(tryLockLibraryFiles(Directory(root.path.toUpperCase())), isNull);
      }
      expect(
        tryLockLibraryFiles(Directory(p.join(root.path, 'originals', '..'))),
        isNull,
      );
      await expectLater(
        lockLibraryFiles(root, waitLimit: Duration.zero),
        throwsStateError,
      );
      await expectLater(
        lockLibraryFiles(root, cancelled: () => true),
        throwsStateError,
      );
    } finally {
      lease.close();
      lease.close();
    }
    expect(await _availableInIsolate(root.path), true);
    final reacquired = tryLockLibraryFiles(root);
    expect(reacquired, isNotNull);
    reacquired!.close();
  });

  test('asynchronous backup acquisition resumes after earlier cleanup releases its lease and does not change reader schema', () async {
    final before = await store
        .customSelect('SELECT name,sql FROM sqlite_master ORDER BY name')
        .get();
    final lease = await lockLibraryFiles(root);
    var acquired = false;
    final waiting = lockLibraryFiles(root).then((value) {
      acquired = true;
      return value;
    });
    await Future<void>.delayed(const Duration(milliseconds: 60));
    expect(acquired, false);
    lease.close();
    (await waiting.timeout(const Duration(seconds: 2))).close();
    final after = await store
        .customSelect('SELECT name,sql FROM sqlite_master ORDER BY name')
        .get();
    expect(
      after.map((row) => row.data).toList(),
      before.map((row) => row.data).toList(),
    );
  });

  test('snapshot failure releases file protection and preserves the original failure', () async {
    store.pauseSnapshot = true;
    store.failSnapshot = true;
    final creating = backup.create(work('failed-snapshot'));
    final failed = expectLater(
      creating,
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          'synthetic snapshot failure',
        ),
      ),
    );
    await store.snapshotReady.future.timeout(const Duration(seconds: 10));
    expect(tryLockLibraryFiles(root), isNull);
    store.continueSnapshot.complete();
    await failed;
    final next = tryLockLibraryFiles(root);
    expect(next, isNotNull);
    next!.close();
  });

  test('worker validation failure releases protection so future maintenance can finish', () async {
    await original.delete();
    await expectLater(
      backup.create(work('failed-worker')),
      throwsFormatException,
    );
    final next = tryLockLibraryFiles(root);
    expect(next, isNotNull);
    next!.close();
    expect(await cover.exists(), true);
  });

  test('selective cancellation interrupts a busy lease wait without changing the library or stealing ownership', () async {
    final inspected = await backup.inspect(
      await backup.create(work('cancel-wait')),
    );
    final service = SelectiveRestore(store, root, root);
    final owner = await lockLibraryFiles(root);
    try {
      var cancelled = false, checks = 0;
      final operation = service.catalog(
        inspected,
        cancelled: () {
          checks++;
          return cancelled;
        },
      );
      final expected = expectLater(operation, throwsFormatException);
      final watch = Stopwatch()..start();
      while (checks < 3 && watch.elapsed < const Duration(seconds: 5)) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(checks, greaterThanOrEqualTo(3));
      cancelled = true;
      await expected.timeout(const Duration(seconds: 2));
      expect(tryLockLibraryFiles(root), isNull);
      expect(await original.readAsString(), text);
      expect((await activeLibrary(root)).path, root.path);
    } finally {
      owner.close();
    }
    final available = tryLockLibraryFiles(root);
    expect(available, isNotNull);
    available!.close();
  });

  test('selective preparation protects its local snapshot files and still refuses activation after a concurrent live purge', () async {
    final incomingRoot = await Directory(p.join(root.path, 'incoming'))
        .create();
    final incoming = ReaderStore(
      File(p.join(incomingRoot.path, 'reader.sqlite')),
    );
    final other = ReaderStore(File(p.join(root.path, 'reader.sqlite')));
    try {
      final incomingFile = File(
        p.join(incomingRoot.path, 'originals', '200.txt'),
      );
      await incomingFile.parent.create();
      await incomingFile.writeAsString('备份中的另一部小说。');
      final imported = await incoming.addBook('导入副本', incomingFile.path);
      await incoming.addBlocks(imported, [const TextBlock(0, 0, '备份中的另一部小说。')]);
      await incoming.setState(imported, 'ready');
      final archive = await LibraryBackup(
        incoming,
        incomingRoot,
        incomingRoot,
      ).create(Directory(p.join(incomingRoot.path, 'export')));
      final inspected = await backup.inspect(archive);
      final service = SelectiveRestore(store, root, root);
      final review = await service.review(inspected, [
        RestoreDecision(
          familyId: (await incoming.bookVersion(imported)).familyId,
          action: RestoreAction.copy,
        ),
      ]);
      expect(review.canPrepare, true);

      store.pauseSnapshot = true;
      final preparing = service.prepare(inspected, review);
      await store.snapshotReady.future.timeout(const Duration(seconds: 10));
      final shelf = ShelfRepository(other, root);
      await shelf.trash(book, true);
      await shelf.purge(book);
      expect(await original.exists(), true);
      expect(await cover.exists(), true);
      store.continueSnapshot.complete();
      final prepared = await preparing;
      await expectLater(
        service.activate(prepared, review),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('当前书库已变化'),
          ),
        ),
      );
      expect((await activeLibrary(root)).path, root.path);
      final preparedRoot = Directory(prepared.directory);
      final result = ReaderStore(
        File(p.join(preparedRoot.path, 'reader.sqlite')),
      );
      try {
        final books = await ShelfRepository(result, preparedRoot).page();
        expect(books.books.length, 2);
        final retained = books.books.singleWhere(
          (entry) => entry.book.id == book,
        );
        expect(await File(retained.book.path).readAsString(), text);
        expect(
          await File(p.join(preparedRoot.path, 'covers', retained.cover))
              .exists(),
          true,
        );
      } finally {
        await result.close();
      }
      expect(await shelf.byId(book), isNull);
      await shelf.cleanup();
      expect(await original.exists(), false);
      expect(await cover.exists(), false);
    } finally {
      await other.close();
      await incoming.close();
    }
  });
}
