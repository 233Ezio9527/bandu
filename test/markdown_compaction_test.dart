import 'dart:convert';

import 'package:bandu_reader/core/ingest_worker.dart';
import 'package:bandu_reader/core/markdown_index_codec.dart';
import 'package:bandu_reader/core/markdown_presentation.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

Future<(ReaderStore, BookEntry, String)> legacy({bool mixed = false}) async {
  final store = ReaderStore.forTest(NativeDatabase.memory());
  final first = '银狐**等候**旅人。\n\n' * 64, second = '旅人*观察*四周。\n\n' * 64;
  final id = await store.addBook('旧 Markdown', '/mock.md');
  await store.addBlocks(id, [
    TextBlock(0, 0, first),
    TextBlock(1, first.length, second),
  ]);
  await store.setState(id, 'ready');
  final parser = MarkdownPresentation();
  final a = parser.add(first, 0), b = parser.add(second, first.length);
  await store.customStatement('INSERT INTO markdown_format VALUES(?,1)', [id]);
  await store.customStatement('INSERT INTO markdown_blocks VALUES(?,?,?)', [
    id,
    0,
    mixed ? encodeMarkdownIndex(a, 0) : jsonEncode(a.toJson()),
  ]);
  await store.customStatement('INSERT INTO markdown_blocks VALUES(?,?,?)', [
    id,
    1,
    jsonEncode(b.toJson()),
  ]);
  await store.saveQuote(await store.selection(id, 2, 20));
  await store.saveReadingState(
    id,
    const ReadingState(offset: 25, fontSize: 22),
  );
  return (store, (await store.books()).single, first + second);
}

void main() {
  test('legacy presentation is compacted without changing source, quote, position or AI usage', () async {
    final (store, book, text) = await legacy();
    addTearDown(store.close);
    final before = await store.window(book.id, 0),
        quote = (await store.quotes(book.id)).single;
    final bytesBefore =
        (await store
                .customSelect(
                  'SELECT SUM(length(config)) n FROM markdown_blocks',
                )
                .getSingle())
            .read<int>('n');
    await store.ensureMarkdownPresentation(book);
    final after = await store.window(book.id, 0);
    expect(after.text, text);
    expect(after.maskedText, before.maskedText);
    expect(
      after.presentation.map((r) => r.toRow()),
      before.presentation.map((r) => r.toRow()),
    );
    expect((await store.quotes(book.id)).single.text, quote.text);
    final state = await store.readingState(book.id);
    expect([state.offset, state.fontSize], [25, 22]);
    expect((await store.usageTotals()).attempts, 0);
    expect(
      (await store
              .customSelect('SELECT version FROM markdown_format')
              .getSingle())
          .read<int>('version'),
      3,
    );
    final configs = await store
        .customSelect('SELECT config FROM markdown_blocks ORDER BY ordinal')
        .get();
    expect(
      configs.every((r) => r.read<String>('config').startsWith('md2:')),
      isTrue,
    );
    expect(
      configs.fold<int>(0, (n, r) => n + r.read<String>('config').length),
      lessThan(bytesBefore ~/ 5),
    );
  });
  test(
    'a cancelled mixed-format conversion remains readable and resumes manually',
    () async {
      final (store, book, text) = await legacy(mixed: true);
      addTearDown(store.close);
      final before = (await store.window(book.id, 0)).maskedText;
      await expectLater(
        store.ensureMarkdownPresentation(book, cancelled: () => true),
        throwsA(isA<ImportCancelled>()),
      );
      expect((await store.window(book.id, 0)).maskedText, before);
      expect(
        (await store
                .customSelect('SELECT version FROM markdown_format')
                .getSingle())
            .read<int>('version'),
        1,
      );
      await store.ensureMarkdownPresentation(book);
      expect((await store.window(book.id, 0)).text, text);
      expect((await store.window(book.id, 0)).maskedText, before);
      expect(
        (await store
                .customSelect('SELECT version FROM markdown_format')
                .getSingle())
            .read<int>('version'),
        3,
      );
    },
  );
}
