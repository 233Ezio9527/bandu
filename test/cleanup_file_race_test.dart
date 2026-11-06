import 'dart:io';

import 'package:bandu_reader/core/read_scope.dart';
import 'package:bandu_reader/core/source_fingerprint.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/generated_cleanup.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/shelf_repository.dart';
import 'package:bandu_reader/data/source_cleanup.dart';
import 'package:bandu_reader/data/source_versions.dart';
import 'package:bandu_reader/ideas/repository.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart' as sqlite;

void main() {
  late Directory root, originals;
  late ReaderStore store;
  late File oldFile, currentFile;
  late int old, current, noteId;
  const oldText = '银狐在桥边等候旅人。';
  const currentText = '新序。银狐在桥边等候旅人。';

  Future<int> seed(String name, String text) async {
    final file = await File(p.join(originals.path, '$name.txt'))
        .writeAsString(text);
    final id = await store.addBook(name, file.path);
    await store.addBlocks(id, [TextBlock(0, 0, text)]);
    await store.setState(id, 'ready');
    await store.saveOriginalFingerprint(
      id,
      '$name.txt',
      'txt',
      await fingerprintLocalFile(file),
    );
    return id;
  }

  Future<List<String>> queue() async =>
      (await store
              .customSelect('SELECT name FROM file_cleanup LIMIT 100')
              .get())
          .map((row) => row.read<String>('name'))
          .toList();

  Future<void> keepOnlyOriginalIntent() => store.customStatement(
    'DELETE FROM file_cleanup WHERE name<>?',
    ['originals/old.txt'],
  );

  Future<void> expectRetainedRecords() async {
    expect(
      (await store.selection(current, 0, currentText.length)).text,
      currentText,
    );
    expect(await currentFile.readAsString(), currentText);
    expect((await IdeaRepository(store).byId(noteId))!.body, '读者保留的旧版想法');
    expect(await store.readRanges(old, 0, oldText.length), [
      SourceRange(0, oldText.length),
    ]);
    expect(await store.sourceRemoved(old), true);
  }

  setUp(() async {
    root = await Directory.systemTemp.createTemp('bandu-cleanup-file-race-');
    originals = await Directory(p.join(root.path, 'originals')).create();
    store = ReaderStore(File(p.join(root.path, 'reader.sqlite')));
    old = await seed('old', oldText);
    current = await seed('current', currentText);
    oldFile = File(p.join(originals.path, 'old.txt'));
    currentFile = File(p.join(originals.path, 'current.txt'));
    final versions = SourceVersions(store, originals);
    await versions.publish(await versions.prepare(old), current);
    await store.markRead(old, [SourceRange(0, oldText.length)]);
    noteId = (await IdeaRepository(store).add(old, '读者保留的旧版想法', [])).id;
    for (final name in ['.bandu-epub-cache', '.bandu-comic-cache']) {
      final cache = await Directory(p.join(originals.path, name, 'old.txt'))
          .create(recursive: true);
      await File(p.join(cache.path, 'image.bin')).writeAsString('保留缓存');
    }
    // Produce a genuine committed removal with pending safe file intents. The
    // initial retry refuses a replaced file; tests restore it before hashing.
    final subscription = store.sourceRemovals.listen((_) {
      oldFile.writeAsStringSync('暂时替换的文件');
    });
    try {
      final cleanup = SourceCleanup(store, root);
      final receipt = await cleanup.commit(await cleanup.inspect(old));
      expect(receipt.filesPending, true);
    } finally {
      await subscription.cancel();
    }
    await oldFile.writeAsString(oldText);
    expect(await queue(), hasLength(3));
  });

  tearDown(() async {
    await store.close();
    if (!p.equals(
          root.parent.absolute.path,
          Directory.systemTemp.absolute.path,
        ) ||
        !p.basename(root.path).startsWith('bandu-cleanup-file-race-')) {
      throw StateError('Unexpected cleanup race fixture');
    }
    await root.delete(recursive: true);
  });

  test('unchanged ownership removes verified pending originals and caches without changing canonical or personal records', () async {
    var verified = 0;
    await ShelfRepository(
      store,
      root,
      verifyCleanupOriginal: (file) async {
        verified++;
        return fingerprintLocalFile(file);
      },
    ).cleanup();
    expect(verified, greaterThan(0));
    expect(await queue(), isEmpty);
    expect(await oldFile.exists(), false);
    for (final name in ['.bandu-epub-cache', '.bandu-comic-cache']) {
      expect(
        await Directory(p.join(originals.path, name, 'old.txt')).exists(),
        false,
      );
    }
    await expectRetainedRecords();
  });

  test('an external owner published after real hashing preserves its original, caches and invalidated deletion intent', () async {
    final firstIntent = (await queue()).first;
    final outside = sqlite.sqlite3.open(p.join(root.path, 'reader.sqlite'));
    outside.execute('PRAGMA foreign_keys=ON');
    var inserted = false, owner = 0;
    try {
      await ShelfRepository(
        store,
        root,
        verifyCleanupOriginal: (file) async {
          final digest = await fingerprintLocalFile(file);
          if (!inserted) {
            inserted = true;
            outside.execute('BEGIN IMMEDIATE');
            outside.execute(
              "INSERT INTO books(title,path,units,blocks,state,kind) VALUES(?,?,?,?, 'ready','text')",
              ['新共享书', oldFile.path, oldText.length, 1],
            );
            owner = outside.lastInsertRowId;
            outside.execute('INSERT INTO blocks VALUES(?,?,?,?)', [
              owner,
              0,
              0,
              oldText,
            ]);
            outside.execute(
              'INSERT INTO book_families(current_book_id) VALUES(?)',
              [owner],
            );
            final family = outside.lastInsertRowId;
            outside.execute('INSERT INTO book_versions VALUES(?,?,1,?,NULL)', [
              owner,
              family,
              'synthetic',
            ]);
            outside.execute('COMMIT');
          }
          return digest;
        },
      ).cleanup();
    } finally {
      outside.close();
    }
    expect(inserted, true);
    expect(await queue(), contains(firstIntent));
    expect(await oldFile.readAsString(), oldText);
    expect((await store.selection(owner, 0, oldText.length)).text, oldText);
    for (final name in ['.bandu-epub-cache', '.bandu-comic-cache']) {
      expect(
        await File(p.join(originals.path, name, 'old.txt', 'image.bin'))
            .readAsString(),
        '保留缓存',
      );
    }
    await expectRetainedRecords();
    // A fresh ownership scan can finish the shared intent without deleting it.
    await ShelfRepository(store, root).cleanup();
    expect(await queue(), isEmpty);
    expect(await oldFile.readAsString(), oldText);
  });

  test('same-connection writes during hashing preserve the intent and real user changes', () async {
    await keepOnlyOriginalIntent();
    var newNote = 0;
    await ShelfRepository(
      store,
      root,
      verifyCleanupOriginal: (file) async {
        final digest = await fingerprintLocalFile(file);
        newNote = (await IdeaRepository(
          store,
        ).add(current, '清理期间新保存的想法', [])).id;
        return digest;
      },
    ).cleanup();
    expect(await queue(), ['originals/old.txt']);
    expect(await oldFile.readAsString(), oldText);
    expect((await IdeaRepository(store).byId(newNote))!.body, '清理期间新保存的想法');
    await expectRetainedRecords();
  });

  test('same-connection DDL during hashing invalidates deletion even without DML counter changes', () async {
    await keepOnlyOriginalIntent();
    final counters = GeneratedCleanup(store);
    final before = await counters.revision();
    await ShelfRepository(
      store,
      root,
      verifyCleanupOriginal: (file) async {
        final digest = await fingerprintLocalFile(file);
        await store.customStatement(
          'CREATE INDEX cleanup_race_book_title ON books(title)',
        );
        return digest;
      },
    ).cleanup();
    final after = await counters.revision();
    expect(after.totalChanges, before.totalChanges);
    expect(after.schemaVersion, greaterThan(before.schemaVersion));
    expect(await queue(), ['originals/old.txt']);
    expect(await oldFile.readAsString(), oldText);
    await expectRetainedRecords();
  });
}
