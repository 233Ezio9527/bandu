import 'dart:convert';

import 'package:bandu_reader/analysis/estimate.dart';
import 'package:bandu_reader/analysis/source_packets.dart';
import 'package:bandu_reader/core/epub_source.dart';
import 'package:bandu_reader/core/epub_presentation.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/core/text_filter_policy.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:crypto/crypto.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late ReaderStore store;
  late AnalysisSources sources;
  setUp(() {
    store = ReaderStore.forTest(NativeDatabase.memory());
    sources = AnalysisSources(store);
  });
  tearDown(() => store.close());
  Future<int> book(String text, {List<TextBlock>? blocks}) async {
    final id = await store.addBook('解析样本', '/synthetic.txt');
    if (blocks != null) {
      await store.addBlocks(id, blocks);
    } else {
      final assembler = BlockAssembler();
      final all = [...assembler.add(text), ...assembler.finish()];
      await store.addBlocks(id, all);
    }
    await store.setState(id, 'ready');
    return id;
  }

  test('packet scan preserves complete canonical source, graphemes and chapter boundaries', () async {
    final text = '前言\r\n${'字' * 2040}👩‍💻a\u0301\r\n${'桥' * 4000}\n结尾。';
    final id = await book(text), split = text.indexOf('桥');
    await store.addChapters(id, [
      ChapterEntry('前段', 'relative-a', 0, split),
      ChapterEntry('后段', 'relative-b', split, text.length),
    ]);
    final snapshot = await sources.snapshot(id, AnalysisScan());
    final packets = await sources.packets(snapshot, AnalysisScan()).toList();
    expect(packets.map((p) => p.source.text).join(), text);
    expect(packets.every((p) => p.source.text.length <= 2048), true);
    expect(
      packets.every((p) => p.source.end <= split || p.source.start >= split),
      true,
    );
    expect(packets.first.chapterOrdinal, 0);
    expect(packets.last.chapterOrdinal, 1);
    for (var i = 1; i < packets.length; i++) {
      expect(packets[i].source.start, packets[i - 1].source.end);
    }
    final from = packets[1].source.start;
    expect(
      (await sources.packets(snapshot, AnalysisScan(), from: from).toList())
          .map((p) => p.source.text)
          .join(),
      text.substring(from),
    );
    final emoji = text.indexOf('👩');
    await expectLater(
      sources.packets(snapshot, AnalysisScan(), from: emoji + 1).drain<void>(),
      throwsStateError,
    );
    await expectLater(
      sources
          .packets(snapshot, AnalysisScan(), from: text.indexOf('\u0301'))
          .drain<void>(),
      throwsStateError,
    );
  });

  test('filters spanning storage and packet edges hide every matched character without changing offsets', () async {
    final text = '${'A' * 2046}广告页${'B' * 3000}';
    final id = await book(
      text,
      blocks: [
        TextBlock(0, 0, text.substring(0, 2047)),
        TextBlock(1, 2047, text.substring(2047)),
      ],
    );
    await store.saveTextFilters(id, [
      const TextFilterRule('广告页', ignoreWhitespace: false),
    ]);
    final snapshot = await sources.snapshot(id, AnalysisScan());
    final packets = await sources.packets(snapshot, AnalysisScan()).toList();
    expect(packets.map((p) => p.source.text).join(), text);
    expect(
      packets.map((p) => p.source.displayText).join(),
      '${'A' * 2046}${'B' * 3000}',
    );
    final estimate = await AnalysisEstimator(sources)
        .estimate(id, AnalysisScan());
    expect(estimate.rawUnits, text.length);
    expect(estimate.visibleUnits, text.length - 3);
    expect(
      estimate.canonicalSha256,
      sha256.convert(utf8.encode(text)).toString(),
    );
    expect(estimate.input.high, greaterThan(estimate.visibleUtf8Bytes));
    expect(estimate.toJson()['exactTokenizer'], false);
  });

  test('whitespace-tolerant filters keep enough neighbouring context across a resumed packet', () async {
    final text = '${'字' * 2020}广${' ' * 100}告\n${' ' * 70}页${'尾' * 3000}';
    final id = await book(text);
    await store.saveTextFilters(id, [const TextFilterRule('广告页')]);
    final source = await sources.snapshot(id, AnalysisScan());
    final packets = await sources.packets(source, AnalysisScan()).toList();
    final from = packets[1].source.start;
    final resumed = await sources
        .packets(source, AnalysisScan(), from: from)
        .toList();
    expect(
      packets.map((p) => p.source.displayText).join(),
      '${'字' * 2020}${'尾' * 3000}',
    );
    expect(
      resumed.map((p) => p.source.displayText).join(),
      packets.skip(1).map((p) => p.source.displayText).join(),
    );
  });

  test('fully filtered input needs zero paid packets; request overhead and output limits are explicit', () async {
    final id = await book('广告' * 2000);
    await store.saveTextFilters(id, [
      const TextFilterRule('广告', ignoreWhitespace: false),
    ]);
    final result = await AnalysisEstimator(sources)
        .estimate(id, AnalysisScan());
    expect(result.rawUnits, 4000);
    expect(result.visibleUnits, 0);
    expect(result.packets, 2);
    expect(result.requests, 0);
    expect(result.total.high, 0);
    expect(result.model, isEmpty);
    expect((await store.usageTotals(bookId: id)).attempts, 0);
  });

  test('metadata is portable across paths; chapter/filter changes invalidate old plans', () async {
    final id = await book('第一章\n原文。');
    await store.addChapters(id, [const ChapterEntry('第一章', 'old-path', 0, 7)]);
    final source = await sources.snapshot(id, AnalysisScan());
    await store.customStatement('UPDATE chapters SET path=? WHERE book_id=?', [
      'restored-path',
      id,
    ]);
    await store.customStatement('UPDATE books SET path=? WHERE id=?', [
      '/restored.txt',
      id,
    ]);
    await sources.validate(source, AnalysisScan());
    await store.customStatement('UPDATE chapters SET title=? WHERE book_id=?', [
      '更名',
      id,
    ]);
    await expectLater(
      sources.validate(source, AnalysisScan()),
      throwsStateError,
    );
    await store.saveTextFilters(id, [const TextFilterRule('原文')]);
    await expectLater(
      sources.packets(source, AnalysisScan()).drain<void>(),
      throwsStateError,
    );
  });

  test('cancelled large preparation stops locally and does not create AI usage or rewrite source', () async {
    final text = '字' * 200000, id = await book(text), scan = AnalysisScan();
    var progressed = 0;
    await expectLater(
      AnalysisEstimator(sources).estimate(
        id,
        scan,
        onProgress: (done, total) {
          progressed = done;
          scan.cancel();
        },
      ),
      throwsA(isA<AnalysisCancelled>()),
    );
    expect(progressed, inInclusiveRange(1, text.length - 1));
    expect((await store.usageTotals()).attempts, 0);
    expect((await sources.book(id)).units, text.length);
  });

  test(
    'EPUB images are isolated skipped packets and never enter paid input',
    () async {
      final id = await store.addBook('图文', '/synthetic.epub');
      const text = '前文。\n[图片：未读秘密]\n后文。';
      final a = text.indexOf('['), z = text.indexOf(']') + 1;
      await store.addBlocks(id, [const TextBlock(0, 0, text)]);
      await store.addPresentation(id, [
        EpubRun(a, z, const EpubStyle(), image: 'cover.png'),
      ]);
      await store.setState(id, 'ready');
      final snapshot = await sources.snapshot(id, AnalysisScan());
      final packets = await sources.packets(snapshot, AnalysisScan()).toList();
      expect(packets.map((p) => p.source.text).join(), text);
      expect(
        packets.map((p) => p.source.displayText).join(),
        isNot(contains('未读秘密')),
      );
      expect(
        packets.where((p) => p.source.start == a).single.source.displayText,
        '',
      );
      final estimate = await AnalysisEstimator(sources)
          .estimate(id, AnalysisScan());
      expect(estimate.visibleUnits, text.length - (z - a));
      expect(estimate.requests, 2);
    },
  );

  test('giant/corrupt blocks and unsupported sources fail before book-sized data reaches Dart', () async {
    final id = await book(
      'x' * 1100000,
      blocks: [TextBlock(0, 0, 'x' * 1100000)],
    );
    final source = await sources.snapshot(id, AnalysisScan());
    await expectLater(
      sources.packets(source, AnalysisScan()).drain<void>(),
      throwsStateError,
    );
    final comic = await store.addBook('漫画', '/synthetic.cbz', kind: 'comic');
    await store.setState(comic, 'ready');
    await expectLater(
      sources.snapshot(comic, AnalysisScan()),
      throwsStateError,
    );
    final pdf = await store.addBook('扫描', '/synthetic.pdf', kind: 'pdf');
    await expectLater(sources.snapshot(pdf, AnalysisScan()), throwsStateError);
    await expectLater(
      sources.snapshot(id, AnalysisScan()..cancel()),
      throwsA(isA<AnalysisCancelled>()),
    );
  });
}
