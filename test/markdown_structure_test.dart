import 'dart:convert';

import 'package:bandu_reader/core/ingest_worker.dart';
import 'package:bandu_reader/core/markdown_index_codec.dart';
import 'package:bandu_reader/core/markdown_presentation.dart';
import 'package:bandu_reader/core/read_scope.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/core/text_filter_policy.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'quotes and nested lists are bounded presentation, not rewritten source',
    () {
      const text = '> 引用**原文**\n> - 组合列表\n  12. 第二项🦊\n\n普通文本';
      final overlay = MarkdownPresentation().add(text, 70);
      expect(overlay.blocks.map((b) => b.kind), ['quote', 'list', 'list']);
      expect(overlay.blocks[1].quoteDepth, 1);
      expect(overlay.blocks[1].marker, '•');
      expect(overlay.blocks[2].marker, '12.');
      expect(overlay.blocks[2].depth, 1);
      expect(
        removeHidden(text, 70, overlay.syntax),
        '引用原文\n组合列表\n第二项🦊\n\n普通文本',
      );
      expect(
        text.substring(
          overlay.blocks[2].start - 70,
          overlay.blocks[2].end - 70,
        ),
        '  12. 第二项🦊',
      );
    },
  );

  test('table state crosses storage blocks; escaped/code pipes stay in their own exact cells', () {
    final parser = MarkdownPresentation();
    const header = '| 名称 | 依据 |\n';
    final first = parser.add(header, 100);
    const body = '| :--- | ---: |\n| 银狐\\|旅人 | `a|b` |\n\n普通|文字\n';
    final next = MarkdownPresentation.fromState(parser.state)
        .add(body, 100 + header.length);
    expect(first.blocks.single.confirmed, false);
    expect(next.blocks.first.kind, 'tableSeparator');
    expect(next.blocks.first.tableId, 100);
    final row = next.blocks.firstWhere((b) => b.kind == 'tableRow');
    expect(row.confirmed, true);
    expect(row.alignments, ['left', 'right']);
    expect(
      row.cells.map(
        (c) => body.substring(
          c.start - 100 - header.length,
          c.end - 100 - header.length,
        ),
      ),
      [r'银狐\|旅人', '`a|b`'],
    );
    expect(next.blocks.last.confirmed, false);
    final encoded = encodeMarkdownIndex(next, 100 + header.length);
    final decoded = decodeMarkdownIndex(
      encoded,
      from: 100 + header.length,
      to: 100 + header.length + body.length,
    );
    expect(
      decoded.blocks.map((b) => b.toRow()),
      next.blocks.map((b) => b.toRow()),
    );
    expect(decoded.syntax, next.syntax);
  });

  test('fenced code, incomplete line tails and ordinary pipes cannot become active tables', () {
    final parser = MarkdownPresentation();
    final first = parser.add('```md\n> 保持字面量\n| A | B |\n', 0);
    const second = '| --- | --- |\n- 代码列表\n```\n普通';
    final next = MarkdownPresentation.fromState(parser.state).add(second, 29);
    expect(first.blocks, isEmpty);
    expect(next.blocks, isEmpty);
    final continued = MarkdownPresentation();
    continued.add('很长的普通行', 0);
    expect(continued.add('> 不是真正引用\n', 7).blocks, isEmpty);
  });

  test('ragged body rows retain extra content and empty cells without inventing source units', () {
    const text = '| A | B |\n| --- | --- |\n| 银狐 | | 第三列 |\n| 旅人 |\n';
    final overlay = MarkdownPresentation().add(text, 500);
    final rows = overlay.blocks.where((b) => b.kind == 'tableRow').toList();
    expect(rows.map((b) => b.cells.length), [2, 3, 1]);
    expect(rows[1].cells[1].start, rows[1].cells[1].end);
    expect(
      text.substring(
        rows[1].cells.last.start - 500,
        rows[1].cells.last.end - 500,
      ),
      '第三列',
    );
    expect(rows.skip(1).every((b) => b.confirmed && b.tableId == 500), true);
    expect(
      decodeMarkdownIndex(
        encodeMarkdownIndex(overlay, 500),
        from: 500,
        to: 500 + text.length,
      ).blocks.map((b) => b.toRow()),
      overlay.blocks.map((b) => b.toRow()),
    );
  });

  test('untrusted cell coordinates and oversized metadata are rejected before rendering', () {
    const source = '| A | B |\n| --- | --- |\n| x | y |\n';
    final overlay = MarkdownPresentation().add(source, 0);
    final value =
        jsonDecode(jsonEncode(overlay.toJson())) as Map<String, dynamic>;
    final blocks = value['blocks'] as List;
    (blocks.last[9] as List).first[0] = -1;
    expect(
      () => MarkdownOverlay.fromJson(value, from: 0, to: source.length),
      throwsFormatException,
    );
    final excessive = MarkdownOverlay(
      const [],
      const [],
      const [],
      blocks: List.filled(4097, const MarkdownBlock(0, 1, 'quote')),
    );
    expect(() => encodeMarkdownIndex(excessive, 0), throwsFormatException);
  });

  test('cancelled v2 upgrade keeps published overlays, then v3 preserves text/quote/progress/filter/scope', () async {
    final store = ReaderStore.forTest(NativeDatabase.memory());
    addTearDown(store.close);
    const first = '> 引用原文\n\n| 名称 | 内容 |\n';
    const second = '| --- | --- |\n| 银狐 | 广告正文🦊 |\n';
    const text = first + second;
    final id = await store.addBook('旧展示', '/owned.md');
    await store.addBlocks(id, [
      const TextBlock(0, 0, first),
      const TextBlock(1, first.length, second),
    ]);
    await store.setState(id, 'ready');
    await store.customStatement('INSERT INTO markdown_format VALUES(?,2)', [
      id,
    ]);
    for (final block in [
      const TextBlock(0, 0, first),
      const TextBlock(1, first.length, second),
    ]) {
      await store.customStatement('INSERT INTO markdown_blocks VALUES(?,?,?)', [
        id,
        block.ordinal,
        encodeMarkdownIndex(const MarkdownOverlay([], [], []), block.start),
      ]);
    }
    final quote = await store.selection(
      id,
      text.indexOf('正文'),
      text.indexOf('正文') + 4,
    );
    await store.saveQuote(quote);
    await store.saveReadingState(
      id,
      ReadingState(offset: quote.start, fontSize: 23),
    );
    await store.markRead(id, [const SourceRange(0, 3)]);
    await store.saveTextFilters(id, [const TextFilterRule('广告')]);
    final book = (await store.books()).single;
    final before = (await store.window(id, 0)).maskedText;
    var checks = 0;
    await expectLater(
      store.ensureMarkdownPresentation(book, cancelled: () => ++checks > 7),
      throwsA(isA<ImportCancelled>()),
    );
    expect((await store.window(id, 0)).maskedText, before);
    expect(
      (await store
              .customSelect('SELECT version FROM markdown_format')
              .getSingle())
          .read<int>('version'),
      2,
    );
    await store.ensureMarkdownPresentation(book);
    final after = await store.window(id, 0);
    expect(after.markdownBlocks.where((b) => b.kind == 'tableRow').length, 2);
    expect(after.markdownBlocks.first.kind, 'quote');
    expect((await store.selection(id, 0, text.length)).text, text);
    expect((await store.quotes(id)).single.text, quote.text);
    expect((await store.quotes(id)).single.start, quote.start);
    expect((await store.readingState(id)).offset, quote.start);
    expect((await store.readingState(id)).fontSize, 23);
    expect((await store.filterPolicy(id)).rules.single.text, '广告');
    expect((await store.readStatistics(id)).units, 3);
    expect((await store.usageTotals()).attempts, 0);
    expect(
      (await store
              .customSelect('SELECT version FROM markdown_format')
              .getSingle())
          .read<int>('version'),
      3,
    );
  });
}
