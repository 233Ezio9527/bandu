import 'package:bandu_reader/core/chapter_pattern.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/core/read_scope.dart';
import 'package:bandu_reader/core/ingest_worker.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/chapter_rules.dart';
import 'package:bandu_reader/data/shelf_repository.dart';
import 'package:bandu_reader/data/reading_options.dart';
import 'package:bandu_reader/data/reader_experience.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

import 'dart:io';

void main() {
  late ReaderStore store;
  setUp(() => store = ReaderStore.forTest(NativeDatabase.memory()));
  tearDown(() => store.close());
  Future<BookEntry> book(List<String> bodies) async {
    final id = await store.addBook('章节测试', 'source.txt');
    var offset = 0;
    await store.addBlocks(id, [
      for (var i = 0; i < bodies.length; i++)
        (() {
          final b = TextBlock(i, offset, bodies[i]);
          offset = b.end;
          return b;
        })(),
    ]);
    await store.setState(id, 'ready');
    return (await store.books()).first;
  }

  test('sample inference handles Chinese, English, Markdown and literal punctuation', () {
    expect(inferChapterPattern(['第十章 石桥', '第十一章 林间']), contains('[章节回卷部篇]'));
    expect(
      inferChapterPattern(['Chapter 1 Opening', 'Chapter 2 Ending']),
      contains('Chapter'),
    );
    expect(inferChapterPattern(['# A', '# B']), contains('#{1,6}'));
    expect(inferChapterPattern(['Vol. 1', 'Vol. 2']), contains(r'Vol\. '));
    expect(() => inferChapterPattern(['甲', '乙']), throwsStateError);
    expect(() => inferChapterPattern(['同一个', '同一个']), throwsArgumentError);
  });
  test('bounded line assembly handles CRLF, blocks and skips oversized lines without false tail headings', () {
    final lines = ChapterLines();
    expect(lines.add(0, '前言\r\n第'), [
      [0, '前言'],
    ]);
    expect(lines.add(5, '一章\r\n正文'), [
      [4, '第一章'],
    ]);
    expect(lines.finish(), [
      [9, '正文'],
    ]);
    final long = ChapterLines();
    expect(long.add(0, 'a' * 1000), isEmpty);
    expect(long.add(1000, '第一章\n第二章'), isEmpty);
    expect(long.finish(), [
      [1004, '第二章'],
    ]);
  });
  test('preview spans block headings and application preserves raw text, quotes, read scope and position', () async {
    final b = await book(['前言\n第', '一章 石桥\n原文一。\n第二', '章 林间\n原文二。']);
    final raw = (await store.selection(b.id, 0, b.units)).text;
    await store.ensureTextChapters(b);
    final quote = await store.selection(
      b.id,
      raw.indexOf('原文二'),
      raw.indexOf('原文二') + 3,
    );
    await store.saveQuote(quote);
    await store.markRead(b.id, [SourceRange(quote.start, quote.end)]);
    await store.saveReadingState(
      b.id,
      ReadingState(offset: quote.start, fontSize: 24, chapterOrdinal: 0),
    );
    final old = (await store.chapters(b.id)).map((e) => e.start).toList();
    final preview = await ChapterRuleJob().preview(
      store,
      b,
      defaultChapterPattern,
    );
    expect(preview.entries.map((e) => e.title), ['前言', '第一章 石桥', '第二章 林间']);
    expect((await store.chapters(b.id)).map((e) => e.start), old);
    await store.applyChapterPreview(preview);
    expect((await store.selection(b.id, 0, b.units)).text, raw);
    expect((await store.quotes(b.id)).single.text, quote.text);
    expect((await store.readStatistics(b.id)).units, 3);
    final saved = await store.readingState(b.id);
    expect(saved.offset, quote.start);
    expect(saved.fontSize, 24);
    expect(saved.chapterOrdinal, 2);
    expect((await store.chapterAt(b.id, quote.start))!.title, '第二章 林间');
  });
  test('custom no-match, bad syntax and canceled previews leave original chapters unchanged', () async {
    final b = await book(['第一章 开始\n正文。']);
    await store.ensureTextChapters(b);
    final before = (await store.chapters(b.id)).map((e) => e.title).toList();
    await expectLater(
      ChapterRuleJob().preview(store, b, '['),
      throwsFormatException,
    );
    await expectLater(
      ChapterRuleJob().preview(store, b, ''),
      throwsArgumentError,
    );
    await expectLater(
      ChapterRuleJob().preview(store, b, r'^不存在$'),
      throwsStateError,
    );
    final job = ChapterRuleJob()..cancel();
    await expectLater(
      job.preview(store, b, defaultChapterPattern),
      throwsA(isA<ImportCancelled>()),
    );
    expect((await store.chapters(b.id)).map((e) => e.title), before);
  });
  test('catastrophic user regex times out in worker without blocking the main isolate', () async {
    final b = await book(['${'a' * 500}!\n']);
    final watch = Stopwatch()..start();
    await expectLater(
      ChapterRuleJob().preview(store, b, r'^(a+)+$'),
      throwsFormatException,
    );
    expect(watch.elapsed, lessThan(const Duration(seconds: 10)));
    expect(await store.chapters(b.id), isEmpty);
  });
  test('default fallback is bounded and custom preview refuses stale source metadata', () async {
    final b = await book(List.filled(20, '正文。' * 1000));
    final preview = await ChapterRuleJob().preview(
      store,
      b,
      defaultChapterPattern,
    );
    expect(preview.entries.length, greaterThan(1));
    expect(preview.entries.first.start, 0);
    expect(preview.entries.last.end, b.units);
    await store.addBlocks(b.id, [TextBlock(b.blocks, b.units, '新内容')]);
    await expectLater(store.applyChapterPreview(preview), throwsStateError);
    expect(await store.chapters(b.id), isEmpty);
  });
  test('chapter rules, examples and helper usage merge with typography and interaction config', () async {
    final b = await book(['正文']);
    final shelf = ShelfRepository(store, Directory.systemTemp);
    const prefs = ChapterRulePreferences(
      pattern: r'^卷[一二三].*$',
      examples: ['卷一 石桥', '卷二 林间'],
    );
    await shelf.saveChapterPreferences(b.id, prefs);
    await shelf.saveReading(b.id, const ReadingOptions(font: 'serif'));
    await shelf.saveExperience(b.id, const ReaderExperience(panelSide: 'left'));
    await shelf.recordChapterAssistUsage(b.id, 13);
    await shelf.recordChapterAssistUsage(b.id, null);
    expect((await shelf.chapterPreferences(b.id)).toJson(), prefs.toJson());
    expect((await shelf.reading(b.id)).font, 'serif');
    expect((await shelf.experience(b.id)).panelSide, 'left');
    expect(
      (await store
              .customSelect('SELECT config FROM reading_options')
              .getSingle())
          .read<String>('config'),
      contains('"unknownTasks":1'),
    );
  });
}
