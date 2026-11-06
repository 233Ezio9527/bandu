import 'dart:io';

import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/chapter_rules.dart';
import 'package:bandu_reader/data/shelf_repository.dart';
import 'package:bandu_reader/ui/chapter_rules_page.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

Future<void> _reveal(WidgetTester tester, Finder finder) async {
  await tester.pump();
  if (finder.evaluate().isEmpty) {
    await tester.scrollUntilVisible(
      finder,
      120,
      scrollable: find.byType(Scrollable).first,
    );
  } else {
    await tester.ensureVisible(finder);
  }
  await tester.pumpAndSettle();
}

Future<void> _settleWorker(WidgetTester tester) async {
  for (var i = 0; i < 100; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 30)),
    );
    await tester.pump(const Duration(milliseconds: 20));
    if (find.text('应用本次预览').evaluate().isNotEmpty) return;
  }
  throw StateError('章节预览未完成');
}

void main() {
  for (final size in [
    const Size(393, 852),
    const Size(852, 393),
    const Size(800, 1280),
    const Size(1280, 800),
  ]) {
    testWidgets(
      'chapter examples, AI suggestion, preview cancellation and apply fit $size',
      (tester) async {
        await tester.binding.setSurfaceSize(size);
        addTearDown(() => tester.binding.setSurfaceSize(null));
        final store = ReaderStore.forTest(NativeDatabase.memory());
        final repo = ShelfRepository(store, Directory.systemTemp);
        const raw = '序言\n卷一 石桥\n第一段正文。\n卷二 林间\n第二段正文。';
        final id = await store.addBook('章节规则', 'source.txt');
        await store.addBlocks(id, [const TextBlock(0, 0, raw)]);
        await store.setState(id, 'ready');
        final book = (await store.books()).single;
        await tester.runAsync(() => store.ensureTextChapters(book));
        var calls = 0;
        bool? applied;
        await tester.pumpWidget(
          MaterialApp(
            home: Builder(
              builder: (context) => Scaffold(
                body: FilledButton(
                  onPressed: () async {
                    applied = await Navigator.push<bool>(
                      context,
                      MaterialPageRoute(
                        builder: (_) => ChapterRulesPage(
                          store: store,
                          repository: repo,
                          book: book,
                          initialExample: '卷一 石桥',
                          suggestPattern: (examples, estimate) async {
                            calls++;
                            expect(examples, ['卷一 石桥', '卷二 林间']);
                            return r'^卷[一二] .+$';
                          },
                        ),
                      ),
                    );
                  },
                  child: const Text('设置章节'),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('设置章节'));
        for (
          var i = 0;
          i < 10 &&
              find.byKey(const ValueKey('chapter-examples')).evaluate().isEmpty;
          i++
        ) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 30)),
          );
          await tester.pump();
        }
        await tester.pumpAndSettle();
        await _reveal(tester, find.byKey(const ValueKey('chapter-examples')));
        await tester.enterText(
          find.byKey(const ValueKey('chapter-examples')),
          '卷一 石桥\n卷二 林间',
        );
        tester.view.viewInsets = const FakeViewPadding(bottom: 160);
        addTearDown(tester.view.resetViewInsets);
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        tester.view.resetViewInsets();
        await tester.pumpAndSettle();
        await _reveal(tester, find.text('根据示例构建正则'));
        await tester.tap(find.text('根据示例构建正则'));
        await tester.pumpAndSettle();
        expect(
          tester
              .widget<TextField>(find.byKey(const ValueKey('chapter-pattern')))
              .controller!
              .text,
          startsWith('^卷'),
        );
        await _reveal(tester, find.text('AI 辅助生成正则'));
        await tester.tap(find.text('AI 辅助生成正则'));
        await tester.pumpAndSettle();
        expect(calls, 1);
        await _reveal(tester, find.text('预览章节'));
        await tester.tap(find.text('预览章节'));
        await _settleWorker(tester);
        expect((await store.chapters(id)).length, 1);
        await _reveal(tester, find.text('应用本次预览'));
        await tester.tap(find.text('应用本次预览'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('取消'));
        await tester.pumpAndSettle();
        expect((await store.chapters(id)).length, 1);
        await tester.tap(find.text('应用本次预览'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('确认应用'));
        for (var i = 0; i < 10 && applied == null; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 30)),
          );
          await tester.pump();
        }
        await tester.pumpAndSettle();
        expect(applied, true);
        expect((await store.chapters(id)).map((e) => e.title), [
          '前言',
          '卷一 石桥',
          '卷二 林间',
        ]);
        expect((await store.selection(id, 0, raw.length)).text, raw);
        expect((await repo.chapterPreferences(id)).examples, [
          '卷一 石桥',
          '卷二 林间',
        ]);
        await tester.tap(find.text('设置章节'));
        await tester.pumpAndSettle();
        await tester.tap(find.byTooltip('撤销上次目录更改'));
        await tester.pumpAndSettle();
        await tester.tap(find.widgetWithText(FilledButton, '恢复目录'));
        await tester.pumpAndSettle();
        expect((await store.chapters(id)).single.title, '正文');
        expect(await store.hasChapterUndo(id), false);
        expect((await store.selection(id, 0, raw.length)).text, raw);
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
        await store.close();
      },
      variant: TargetPlatformVariant({
        TargetPlatform.android,
        TargetPlatform.windows,
      }),
    );
  }
}
