import 'dart:io';

import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/migration_snapshot.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart' as sql;

import 'helpers/legacy_schema.dart';

void main() {
  test('schema21 upgrade preserves Markdown text, quote offsets and reading state with a pre-upgrade snapshot', () async {
    final parent = Directory('D:/codex-toolchains/temp/bandu');
    await parent.create(recursive: true);
    final root = await parent.createTemp('md-upgrade-v038-');
    ReaderStore? opened;
    try {
      const text = '# 河岸\n\n银狐**等候**旅人。\n';
      final path = '${root.path}/reader.sqlite',
          source = File('${root.path}/source.md');
      await source.writeAsString(text);
      final seed = ReaderStore(File(path));
      final book = await seed.addBook('旧 Markdown', source.path);
      await seed.addBlocks(book, [const TextBlock(0, 0, text)]);
      await seed.setState(book, 'ready');
      final a = text.indexOf('银狐'), b = text.indexOf('旅人') + 2;
      await seed.saveQuote(await seed.selection(book, a, b));
      await seed.saveReadingState(book, ReadingState(offset: a, fontSize: 22));
      await seed.close();
      final legacy = sql.sqlite3.open(path);
      removeFutureFixtureTables(legacy, 21);
      legacy.execute('PRAGMA user_version=21');
      legacy.close();
      final snapshot = await snapshotBeforeUpgrade(path);
      expect(snapshot, isNotNull);
      final preserved = sql.sqlite3.open(
        snapshot!,
        mode: sql.OpenMode.readOnly,
      );
      try {
        expect(
          preserved.select('PRAGMA user_version').single.values.single,
          21,
        );
        expect(
          preserved
              .select(
                "SELECT count(*) n FROM sqlite_master WHERE name='markdown_format'",
              )
              .single['n'],
          0,
        );
        expect(preserved.select('SELECT start,end FROM quotes').single.values, [
          a,
          b,
        ]);
      } finally {
        preserved.close();
      }
      opened = ReaderStore(File(path));
      final entry = (await opened.books()).single;
      await opened.ensureMarkdownPresentation(entry);
      expect((await opened.selection(book, 0, text.length)).text, text);
      final quote = (await opened.quotes(book)).single;
      expect(
        [quote.start, quote.end, quote.text],
        [a, b, text.substring(a, b)],
      );
      final state = await opened.readingState(book);
      expect([state.offset, state.fontSize], [a, 22]);
      expect((await opened.window(book, 0)).markdownResources, isNotNull);
      expect((await opened.usageTotals()).attempts, 0);
      expect(await snapshotBeforeUpgrade(path), isNull);
      expect(await source.readAsString(), text);
    } finally {
      await opened?.close();
      if (!root.path
          .replaceAll('\\', '/')
          .contains('/temp/bandu/md-upgrade-v038-')) {
        throw StateError('Unexpected test root');
      }
      await root.delete(recursive: true);
    }
  });
}
