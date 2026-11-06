import 'package:bandu_reader/core/epub_presentation.dart';
import 'package:bandu_reader/core/epub_source.dart';
import 'package:bandu_reader/core/highlight_index.dart';
import 'package:bandu_reader/core/read_scope.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/core/text_filter_policy.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/ui/continuous_reader.dart';
import 'package:bandu_reader/ui/epub_surface.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';

import 'helpers/real_ui_wait.dart';
import 'helpers/painted_source_marks.dart';

List<PaintedSourceMark> paintedSpans(WidgetTester tester) =>
    paintedSourceMarks(tester);

void main() {
  test(
    'highlight lookup clips, merges overlaps and excludes unrelated ranges',
    () {
      final index = SourceHighlightIndex([
        ...List.generate(5000, (i) => SourceRange(i * 10, i * 10 + 3)),
        const SourceRange(20002, 20007),
        const SourceRange(20007, 20009),
        const SourceRange(-2, 1),
      ]);
      expect(index.overlapping(20001, 20011).toList(), [
        const SourceRange(20001, 20009),
        const SourceRange(20010, 20011),
      ]);
      expect(index.overlapping(3, 10), isEmpty);
      expect(index.overlapping(2, 2), isEmpty);
    },
  );

  for (final size in [
    const Size(393, 852),
    const Size(852, 393),
    const Size(800, 1280),
    const Size(1280, 800),
  ]) {
    testWidgets(
      'persistent marks preserve EPUB styles and masked source at $size',
      (tester) async {
        await tester.binding.setSurfaceSize(size);
        addTearDown(() => tester.binding.setSurfaceSize(null));
        const text = '章节标题\n\n银狐走过石桥。广告。\n\n林舟打开地图。\n\n';
        const start = 4096;
        final ad = text.indexOf('广告');
        final first = text.indexOf('银狐'), second = text.indexOf('林舟');
        final window = ReadingWindow(
          7,
          [const TextBlock(0, start, text)],
          epubPath: '/test.epub',
          hidden: [SourceRange(start + ad, start + ad + 3)],
          presentation: [
            const EpubRun(
              start,
              start + 4,
              EpubStyle(scale: 1.7, bold: true, align: 'center'),
            ),
            EpubRun(start + 4, start + text.length, const EpubStyle(indent: 2)),
          ],
        );
        Widget app(List<SourceRange> marks) => MaterialApp(
          home: Scaffold(
            body: EpubSurface(
              window: window,
              fontSize: 20,
              savedHighlights: marks,
              onSelection: (_) {},
            ),
          ),
        );
        await tester.pumpWidget(
          app([
            const SourceRange(start + 1, start + 3),
            SourceRange(start + first, start + first + 2),
            SourceRange(start + second, start + second + 2),
          ]),
        );
        await tester.pumpAndSettle();
        expect(paintedSpans(tester).map((s) => s.text).join(), '节标银狐林舟');
        final heading = paintedSpans(tester).first;
        expect(heading.style!.fontWeight, FontWeight.bold);
        expect(heading.style!.fontSize, 34);
        expect(
          paintedSpans(tester).any((s) => s.text.contains('\u2003')),
          isFalse,
        );
        final textBefore = tester
            .renderObjectList<RenderParagraph>(find.byType(RichText))
            .map((p) => p.text.toPlainText())
            .join();
        expect(textBefore, isNot(contains('广告')));
        final scroll = tester
            .widget<SingleChildScrollView>(
              find.byKey(const ValueKey('epub-scroll')),
            )
            .controller!;
        final offset = scroll.offset;
        await tester.pumpWidget(app(const []));
        await tester.pumpAndSettle();
        expect(paintedSpans(tester), isEmpty);
        expect(scroll.offset, offset);
        expect(
          tester
              .renderObjectList<RenderParagraph>(find.byType(RichText))
              .map((p) => p.text.toPlainText())
              .join(),
          textBefore,
        );
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets(
    'old saved marks survive reopen, refresh deletion and keep source gaps unread',
    (tester) async {
      final store = ReaderStore.forTest(NativeDatabase.memory());
      addTearDown(store.close);
      final id = await tester.runAsync(() async {
        final id = await store.addBook('划线', '/novel.txt');
        const text = '银狐走过石桥。\n\n林舟打开地图。\n\n后文没有阅读。';
        await store.addBlocks(id, [const TextBlock(0, 0, text)]);
        await store.setState(id, 'ready');
        await store.saveTextFilters(id, [const TextFilterRule('没有')]);
        await store.saveQuote(await store.selection(id, 0, 2));
        for (var i = 0; i < 40; i++) {
          await store.saveQuote(
            await store.selection(
              id,
              text.indexOf('后文'),
              text.indexOf('后文') + 2,
            ),
          );
        }
        return id;
      });
      const text = '银狐走过石桥。\n\n林舟打开地图。\n\n后文没有阅读。';
      SourceSelection? selection;
      String? error;
      Widget app(int rev, {int key = 0}) => MaterialApp(
        home: Scaffold(
          body: ContinuousReader(
            key: ValueKey(key),
            store: store,
            bookId: id!,
            chapter: const ChapterEntry('正文', '', 0, text.length),
            firstOrdinal: 0,
            lastOrdinal: 0,
            targetOrdinal: 0,
            targetOffset: 0,
            fontSize: 20,
            marksRevision: rev,
            onSelection: (s) => selection = s,
            onError: (s) => error = s,
            onPosition: (_) {},
          ),
        ),
      );
      await tester.pumpWidget(app(0));
      await waitForRealUi(
        tester,
        () => paintedSpans(tester).any((s) => s.text == '银狐'),
      );
      expect(paintedSpans(tester).map((s) => s.text).join(), '银狐后文');
      final recent = await tester.runAsync(() => store.quotes(id!));
      expect(recent!.any((q) => q.start == 0), isFalse);
      await tester.pumpWidget(const SizedBox());
      await tester.pumpWidget(app(0, key: 1));
      await waitForRealUi(
        tester,
        () => paintedSpans(tester).any((s) => s.text == '银狐'),
      );
      await tester.runAsync(() async {
        final marks = await store.readingMarks(id!);
        // The oldest quote is deliberately outside the newest marks page.
        expect(marks.any((m) => m.source.start == 0), isFalse);
        var page = marks;
        while (page.last.source.start != 0) {
          page = await store.readingMarks(id, before: page.last.id);
        }
        await store.deleteReadingMark(id, page.last.id);
      });
      await tester.pumpWidget(app(1, key: 1));
      await waitForRealUi(
        tester,
        () => !paintedSpans(tester).any((s) => s.text == '银狐'),
      );
      expect(paintedSpans(tester).map((s) => s.text).join(), '后文');
      expect(
        await tester.runAsync(() => store.readRanges(id!, 0, text.length)),
        isEmpty,
      );
      expect(selection, isNull);
      expect(error, isNull);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    },
  );
}
