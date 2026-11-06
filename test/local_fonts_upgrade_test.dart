import 'package:bandu_reader/data/schema_version.dart';

import 'dart:io';

import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/migration_snapshot.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart' as sql;

import 'helpers/legacy_schema.dart';

void main() {
  test(
    'schema23 upgrade snapshots the old library and preserves original anchors',
    () async {
      final parent = Directory('D:/codex-toolchains/temp/bandu');
      await parent.create(recursive: true);
      final root = await parent.createTemp('font-upgrade-v040-');
      ReaderStore? opened;
      try {
        final path = '${root.path}/reader.sqlite',
            seed = ReaderStore(File('${root.path}/reader.sqlite'));
        const text = '银狐在石桥等候。';
        final id = await seed.addBook('旧库', '/owned-fixture.txt');
        await seed.addBlocks(id, [const TextBlock(0, 0, text)]);
        await seed.saveQuote(await seed.selection(id, 0, 2));
        await seed.saveReadingState(
          id,
          const ReadingState(offset: 3, fontSize: 22),
        );
        await seed.close();
        final legacy = sql.sqlite3.open(path);
        removeFutureFixtureTables(legacy, 23);
        legacy.execute('PRAGMA user_version=23');
        legacy.close();
        final snapshot = await snapshotBeforeUpgrade(path);
        expect(snapshot, isNotNull);
        final before = sql.sqlite3.open(snapshot!, mode: sql.OpenMode.readOnly);
        try {
          expect(before.select('PRAGMA user_version').single.values.single, 23);
          expect(
            before.select(
              "SELECT name FROM sqlite_master WHERE name='local_fonts'",
            ),
            isEmpty,
          );
        } finally {
          before.close();
        }
        opened = ReaderStore(File(path));
        expect(await opened.localFonts(), isEmpty);
        expect(opened.schemaVersion, readerSchemaVersion);
        expect((await opened.selection(id, 0, text.length)).text, text);
        expect((await opened.quotes(id)).single.text, '银狐');
        expect((await opened.readingState(id)).offset, 3);
        expect((await opened.usageTotals()).attempts, 0);
        expect(await snapshotBeforeUpgrade(path), isNull);
      } finally {
        await opened?.close();
        if (!root.path
            .replaceAll('\\', '/')
            .contains('/temp/bandu/font-upgrade-v040-')) {
          throw StateError('Unexpected test root');
        }
        await root.delete(recursive: true);
      }
    },
  );
}
