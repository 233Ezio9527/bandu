import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/core/read_scope.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/library_backup.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/shelf_repository.dart';
import 'package:bandu_reader/graph/graph_source.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart' as sql;

void main() {
  late Directory root;
  late ReaderStore store;
  late GraphSource source;
  late ShelfRepository shelf;

  const read = '阿青守着石桥。';
  const text = '$read雨停后她才动身。';

  setUp(() async {
    root = await Directory.systemTemp.createTemp('bandu-graph-lifecycle-');
    store = ReaderStore(File(p.join(root.path, 'reader.sqlite')));
    source = GraphSource(store, root);
    shelf = ShelfRepository(store, root, discardGraphCache: source.purge);
  });

  tearDown(() async {
    await source.close();
    await store.close();
    if (!p.equals(
          root.parent.absolute.path,
          Directory.systemTemp.absolute.path,
        ) ||
        !p.basename(root.path).startsWith('bandu-graph-lifecycle-')) {
      throw StateError('Unexpected test root');
    }
    await root.delete(recursive: true);
  });

  Future<int> cachedBook(String title, String filename) async {
    final original = File(p.join(root.path, 'originals', filename));
    await original.parent.create(recursive: true);
    await original.writeAsString(text);
    final book = await store.addBook(title, original.path);
    await store.addBlocks(book, [const TextBlock(0, 0, text)]);
    await store.setState(book, 'ready');
    await store.markRead(book, [SourceRange(0, read.length)]);
    await store.saveReadingState(book, ReadingState(offset: read.length));
    final scope = await source.scope(book, read.length);
    final chunk = await source.missing(scope).single;
    expect(chunk.text, read);
    await source.save(scope, chunk, {
      'nodes': [
        {
          'id': 'a',
          'name': '阿青',
          'kind': 'character',
          'protagonist': false,
          'quote': read,
        },
      ],
      'edges': [],
    });
    expect(await source.fragments(scope).length, 1);
    return book;
  }

  test('permanently removing a book deletes its physical graph fragments and keeps other books', () async {
    final removed = await cachedBook('将删除的书', 'first.txt');
    final kept = await cachedBook('保留的书', 'second.txt');

    await shelf.trash(removed, true);
    await shelf.purge(removed);
    expect(await shelf.byId(removed), isNull);

    // A deleted book also fails source authorization. Check the sidecar itself
    // so that inaccessible but physically retained fragments would fail.
    final db = sql.sqlite3.open(
      p.join(root.path, 'graph-cache', 'graph.sqlite'),
      mode: sql.OpenMode.readOnly,
    );
    try {
      final owners = db
          .select('SELECT book FROM fragments')
          .map((row) => row['book']);
      expect(owners, [kept]);
    } finally {
      db.close();
    }
    expect(
      await source.fragments(await source.scope(kept, read.length)).length,
      1,
    );
  });

  test('full restore retains reading position and ranges and leaves only read text eligible for graph regeneration', () async {
    final book = await cachedBook('可恢复的书', 'roundtrip.txt');
    final service = LibraryBackup(store, root, root);
    final archive = await service.create(Directory(p.join(root.path, 'work')));
    expect(
      latin1.decode(await archive.readAsBytes()),
      isNot(contains('graph-cache/graph.sqlite')),
    );
    final preview = await service.inspect(archive);
    await service.activate(preview, expectedActiveLibrary: root.path);
    final restoredRoot = await activeLibrary(root);
    expect(restoredRoot.path, preview.directory);
    expect(
      await Directory(p.join(restoredRoot.path, 'graph-cache')).exists(),
      isFalse,
    );

    final restored = ReaderStore(
      File(p.join(restoredRoot.path, 'reader.sqlite')),
    );
    final restoredSource = GraphSource(restored, restoredRoot);
    try {
      final state = await restored.readingState(book);
      expect(state.offset, read.length);
      final ranges = await restored.readRanges(book, 0, text.length);
      expect(ranges.map((r) => (r.start, r.end)), [(0, read.length)]);
      final scope = await restoredSource.scope(book, state.offset);
      expect(await restoredSource.fragments(scope).isEmpty, isTrue);
      expect((await restoredSource.missing(scope).single).text, read);
    } finally {
      await restoredSource.close();
      await restored.close();
    }
  });
}
