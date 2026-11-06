import 'dart:io';
import 'dart:math';

import 'package:characters/characters.dart';
import 'package:bandu_reader/core/chapter_segments.dart';
import 'package:bandu_reader/core/chapter_pattern.dart';
import 'package:bandu_reader/core/ingest_worker.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/chapter_rules.dart';
import 'package:bandu_reader/data/shelf_repository.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('random input chunks retain paragraph and Unicode boundaries with a bounded suffix', () {
    final random = Random(1616);
    for (var trial = 0; trial < 50; trial++) {
      final text = List.generate(
        12000 + random.nextInt(12000),
        (_) => ['甲', '🙂', 'e\u0301', '👨‍👩‍👧‍👦', '\n'][random.nextInt(5)],
      ).join();
      final segments = AutomaticChapterSegments();
      var cursor = 0;
      while (cursor < text.length) {
        final end = min(text.length, cursor + 1 + random.nextInt(2500));
        segments.add(cursor, text.substring(cursor, end));
        cursor = end;
      }
      segments.finish();
      final boundaries = <int>{0};
      var end = 0;
      for (final cluster in text.characters) {
        end += cluster.length;
        boundaries.add(end);
      }
      expect(segments.starts.every(boundaries.contains), true);
      expect(segments.peakPendingUnits, lessThanOrEqualTo(9000));
      expect(segments.starts.first, 0);
      for (var i = 1; i < segments.starts.length; i++) {
        expect(
          segments.starts[i] - segments.starts[i - 1],
          inInclusiveRange(1500, 3000),
        );
      }
      expect(text.length - segments.starts.last, lessThanOrEqualTo(3000));
    }
  });
  test('20M no-newline source stays bounded; section limits do not accumulate further starts', () {
    final segments = AutomaticChapterSegments();
    final chunk = '正文长段' * 1000;
    var cursor = 0;
    while (cursor < 20000000) {
      final text = chunk.substring(0, min(chunk.length, 20000000 - cursor));
      segments.add(cursor, text);
      cursor += text.length;
    }
    segments.finish();
    expect(segments.starts.length, 6667);
    expect(segments.peakPendingUnits, lessThanOrEqualTo(9000));
    final limited = AutomaticChapterSegments(maxSegments: 1)
      ..add(0, '文' * 10000)
      ..add(10000, '文' * 100000)
      ..finish();
    expect(limited.starts.length, 2);
    expect(limited.exceedsLimit, true);
    expect((AutomaticChapterSegments()..finish()).starts, isEmpty);
    expect(
      () => AutomaticChapterSegments(targetUnits: 999),
      throwsArgumentError,
    );
    expect(
      () => AutomaticChapterSegments(targetUnits: 50001),
      throwsArgumentError,
    );
    expect(() => AutomaticChapterSegments().add(1, '错位'), throwsStateError);
  });
  test(
    'short heading-like prefixes do not produce tiny automatic sections',
    () {
      final segments = AutomaticChapterSegments()
        ..add(0, '引子\n${'正文' * 5000}')
        ..finish();
      expect(segments.starts[1], inInclusiveRange(2990, 3000));
      final paragraphs = AutomaticChapterSegments()
        ..add(0, '${'文' * 2500}\n${'文' * 5500}')
        ..finish();
      expect(paragraphs.starts[1], 2501);
    },
  );
  test('per-book lengths survive config merge; changing preferences does not replace existing chapters', () async {
    final store = ReaderStore.forTest(NativeDatabase.memory());
    try {
      final id = await store.addBook('自定义长度', '/test.txt');
      await store.addBlocks(
        id,
        List.generate(4, (i) => TextBlock(i, i * 4096, '文' * 4096)),
      );
      await store.setState(id, 'ready');
      final repo = ShelfRepository(store, Directory.systemTemp);
      await repo.saveChapterPreferences(
        id,
        const ChapterRulePreferences(segmentUnits: 5000),
      );
      final book = (await store.books()).single;
      await store.ensureTextChapters(book);
      final first = await store.chapters(id);
      expect(first.length, 4);
      expect(first[1].start, 5000);
      expect(first.last.end, 16384);
      await repo.saveChapterPreferences(
        id,
        const ChapterRulePreferences(segmentUnits: 3000),
      );
      await store.ensureTextChapters(book);
      expect(
        (await store.chapters(id)).map((e) => e.start),
        first.map((e) => e.start),
      );
      final preview = await ChapterRuleJob().preview(
        store,
        book,
        defaultChapterPattern,
        segmentUnits: 3000,
      );
      expect(preview.entries.length, 6);
      await store.applyChapterPreview(preview);
      expect((await store.chapters(id))[1].start, 3000);
      expect(ChapterRulePreferences.fromJson({}).segmentUnits, 3000);
    } finally {
      await store.close();
    }
  });
  test('initial detection joins cross-block titles, and cancellation never publishes a partial directory', () async {
    final store = ReaderStore.forTest(NativeDatabase.memory());
    try {
      final id = await store.addBook('跨块', '/headings.txt');
      await store.addBlocks(id, [
        const TextBlock(0, 0, '前言\n第'),
        const TextBlock(1, 4, '一章 石桥\n正文\n第二'),
        const TextBlock(2, 15, '章 林间\n尾声'),
      ]);
      await store.setState(id, 'ready');
      final book = (await store.books()).single;
      await expectLater(
        store.ensureTextChapters(book, isCancelled: () => true),
        throwsA(isA<ImportCancelled>()),
      );
      expect(await store.chapters(id), isEmpty);
      await store.ensureTextChapters(book);
      expect((await store.chapters(id)).map((e) => e.title), [
        '前言',
        '第一章 石桥',
        '第二章 林间',
      ]);
    } finally {
      await store.close();
    }
  });
}
