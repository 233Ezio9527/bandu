import 'dart:async';
import 'dart:io';

import 'package:bandu_reader/core/epub_source.dart';
import 'package:bandu_reader/core/epub_presentation.dart';
import 'package:bandu_reader/core/epub_visual_position.dart';
import 'package:bandu_reader/core/read_scope.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/main.dart';
import 'package:bandu_reader/ui/continuous_reader.dart';
import 'package:bandu_reader/ui/epub_surface.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';

import 'reading_workflow_test.dart' show settleDatabase;
import 'epub_ingest_test.dart' show fixture;
import 'helpers/real_ui_wait.dart';

class _DelayedOriginStore extends ReaderStore {
  _DelayedOriginStore(this.delayedOrdinal)
    : super.forTest(NativeDatabase.memory());
  final int delayedOrdinal;
  final entered = Completer<void>();
  final release = Completer<void>();

  @override
  Future<ReadingWindow> chapterWindow(
    int bookId,
    int ordinal,
    ChapterEntry chapter,
  ) async {
    final window = await super.chapterWindow(bookId, ordinal, chapter);
    if (ordinal == delayedOrdinal && !release.isCompleted) {
      if (!entered.isCompleted) entered.complete();
      await release.future;
    }
    return window;
  }
}

class _ImageWindowStore extends ReaderStore {
  _ImageWindowStore(this.imageWindow) : super.forTest(NativeDatabase.memory());
  final ReadingWindow imageWindow;

  @override
  Future<ReadingWindow> chapterWindow(
    int bookId,
    int ordinal,
    ChapterEntry chapter,
  ) async => imageWindow;
}

void main() {
  test(
    'TXT headings and automatic fallback produce continuous chapter ranges',
    () async {
      final store = ReaderStore.forTest(NativeDatabase.memory());
      final id = await store.addBook('章节', '/a.txt');
      const a = '前言。\n\n第一章 狐狸\n\n正文一。\n\n';
      const b = '第二章 地图\n\n正文二。\n\n';
      await store.addBlocks(id, [
        const TextBlock(0, 0, a),
        const TextBlock(1, a.length, b),
      ]);
      await store.setState(id, 'ready');
      await store.ensureTextChapters((await store.books()).single);
      final chapters = await store.chapters(id);
      expect(chapters.map((c) => c.title), ['前言', '第一章 狐狸', '第二章 地图']);
      final clipped = await store.chapterWindow(id, 0, chapters[1]);
      expect(clipped.start, a.indexOf('第一章'));
      expect(clipped.text, a.substring(a.indexOf('第一章')));
      expect((await store.adjacentChapter(id, 1, 1))!.title, '第二章 地图');
      final fallback = await store.addBook('无章节', '/b.txt');
      await store.addBlocks(
        fallback,
        List.generate(20, (i) => TextBlock(i, i * 4096, '文' * 4096)),
      );
      await store.setState(fallback, 'ready');
      await store.ensureTextChapters((await store.books()).first);
      final sections = await store.chapters(fallback);
      expect(sections.length, 28);
      expect(sections.first.start, 0);
      expect(sections.last.end, 81920);
      for (var i = 1; i < sections.length; i++) {
        expect(sections[i - 1].end, sections[i].start);
      }
      await store.close();
    },
  );

  testWidgets(
    'long chapter scroll loads later blocks without a page action and releases distant groups',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(700, 600));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final store = ReaderStore.forTest(NativeDatabase.memory());
      final id = await store.addBook('长章节', '/long.txt');
      final blocks = <TextBlock>[];
      var offset = 0;
      for (var i = 0; i < 100; i++) {
        final body = '标记$i\n${'这是一行正文，用于连续滚动。\n' * 10}\n';
        blocks.add(TextBlock(i, offset, body));
        offset += body.length;
      }
      await store.addBlocks(id, blocks);
      int position = 0;
      String? error;
      final chapter = ChapterEntry('长章节', '', 0, offset);
      Widget app(int target) => MaterialApp(
        home: Scaffold(
          body: ContinuousReader(
            key: ValueKey(target),
            store: store,
            bookId: id,
            chapter: chapter,
            firstOrdinal: 0,
            lastOrdinal: 99,
            targetOrdinal: target,
            targetOffset: blocks[target].start,
            fontSize: 20,
            onSelection: (_) {},
            onPosition: (p) => position = p,
            onError: (e) => error = e,
          ),
        ),
      );
      await tester.pumpWidget(app(0));
      await settleDatabase(tester);
      final scroll = tester
          .widget<CustomScrollView>(
            find.byKey(const ValueKey('chapter-scroll')),
          )
          .controller!;
      expect(find.byType(EpubSurface).evaluate().length, lessThanOrEqualTo(4));
      final firstPosition = position;
      for (var i = 0; i < 20; i++) {
        scroll.jumpTo(
          (scroll.offset + 450).clamp(
            scroll.position.minScrollExtent,
            scroll.position.maxScrollExtent,
          ),
        );
        await settleDatabase(tester);
      }
      expect(position, greaterThan(firstPosition + blocks[0].text.length * 4));
      expect(find.byType(EpubSurface).evaluate().length, lessThanOrEqualTo(5));
      expect(error, isNull);
      await tester.pumpWidget(app(50));
      await settleDatabase(tester);
      expect(
        position,
        inInclusiveRange(blocks[50].start - 40, blocks[50].start + 40),
      );
      final targetBody = tester
          .widgetList<EpubSurface>(find.byType(EpubSurface))
          .firstWhere(
            (s) =>
                s.window.start <= blocks[50].start &&
                s.window.start + s.window.text.length > blocks[50].start,
          );
      final point = tester
          .state<EpubSurfaceState>(find.byWidget(targetBody))
          .pointForSource(blocks[50].start)!;
      final middleScroll = tester
          .widget<CustomScrollView>(
            find.byKey(const ValueKey('chapter-scroll')),
          )
          .controller!;
      final boundaryGeometry = [
        for (final surface in tester.widgetList<EpubSurface>(
          find.byType(EpubSurface),
        ))
          (
            surface.window.start,
            surface.window.start + surface.window.text.length,
            tester
                .state<EpubSurfaceState>(find.byWidget(surface))
                .pointForSource(blocks[50].start),
          ),
      ];
      expect(
        point.dy,
        inInclusiveRange(0, 60),
        reason:
            'scroll=${middleScroll.offset}, min=${middleScroll.position.minScrollExtent}, max=${middleScroll.position.maxScrollExtent}; targetRect=${tester.getRect(find.byKey(const ValueKey('chapter-scroll')))}; sourceBoundaries=$boundaryGeometry',
      );
      for (var i = 0; i < 4; i++) {
        middleScroll.jumpTo(
          (middleScroll.offset - 400).clamp(
            middleScroll.position.minScrollExtent,
            middleScroll.position.maxScrollExtent,
          ),
        );
        await settleDatabase(tester);
      }
      expect(position, lessThan(blocks[50].start));
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      await store.close();
    },
  );

  testWidgets(
    'opening boundary waits for its delayed owning group and aligns the next glyph rather than the predecessor end caret',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(700, 600));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final store = _DelayedOriginStore(50);
      final book = await store.addBook('异步边界锚点', '/delayed-boundary.txt');
      final blocks = <TextBlock>[];
      var offset = 0;
      for (var i = 0; i < 100; i++) {
        final text = '标记$i\n${'边界之前和之后必须按原文位置对齐。\n' * 10}\n';
        blocks.add(TextBlock(i, offset, text));
        offset += text.length;
      }
      await store.addBlocks(book, blocks);
      final target = blocks[50].start;
      final positions = <int>[];
      try {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: ContinuousReader(
                store: store,
                bookId: book,
                chapter: ChapterEntry('长章节', '', 0, offset),
                firstOrdinal: 0,
                lastOrdinal: 99,
                targetOrdinal: 50,
                targetOffset: target,
                fontSize: 20,
                onSelection: (_) {},
                onPosition: positions.add,
                onError: (error) => fail(error),
              ),
            ),
          ),
        );
        await waitForRealUi(tester, () => store.entered.isCompleted);
        // Make the preceding group visible while the opening group is still
        // held. Otherwise this centre sliver need only mount its successor.
        final openingScroll = tester
            .widget<CustomScrollView>(
              find.byKey(const ValueKey('chapter-scroll')),
            )
            .controller!;
        openingScroll.jumpTo(-120);
        await waitForRealUi(
          tester,
          () => tester
              .widgetList<EpubSurface>(find.byType(EpubSurface))
              .any(
                (surface) =>
                    surface.window.start + surface.window.text.length == target,
              ),
        );
        final neighbours = tester
            .widgetList<EpubSurface>(find.byType(EpubSurface))
            .toList();
        expect(
          neighbours.any(
            (surface) =>
                surface.window.start + surface.window.text.length == target,
          ),
          true,
          reason:
              'target=$target, windows=${neighbours.map((surface) => (surface.window.start, surface.window.start + surface.window.text.length)).toList()}',
        );
        expect(
          positions,
          isEmpty,
          reason: 'A neighbour endpoint must not finish opening before the owning source group loads',
        );
        store.release.complete();
        await settleDatabase(tester);
        final owner = tester
            .widgetList<EpubSurface>(find.byType(EpubSurface))
            .singleWhere(
              (surface) =>
                  surface.window.start <= target &&
                  target < surface.window.start + surface.window.text.length,
            );
        final point = tester
            .state<EpubSurfaceState>(find.byWidget(owner))
            .pointForSource(target)!;
        expect(point.dy, closeTo(28, .5));
        expect(positions, isNotEmpty);
        expect(positions.last, target);
        expect(
          find.byType(EpubSurface).evaluate().length,
          lessThanOrEqualTo(5),
        );
        expect(tester.takeException(), isNull);
      } finally {
        if (!store.release.isCompleted) store.release.complete();
        await tester.pumpWidget(const SizedBox.shrink());
        await store.close();
      }
    },
  );

  testWidgets(
    'image reflow retains the opening image fraction until a real scroll then preserves the viewed fraction',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(700, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final root = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('bandu-image-reflow-'),
      ))!;
      final epub = (await tester.runAsync(
        () async => fixture(
          root,
          documents: const ['<p></p>'],
          assets: {
            'OEBPS/Images/cover.png': await File(
              'test/fixtures/epub-image-only/green.png',
            ).readAsBytes(),
          },
        ),
      ))!;
      final store = _ImageWindowStore(
        ReadingWindow(
          1,
          [const TextBlock(0, 0, '')],
          epubPath: epub.path,
          presentation: [
            for (var i = 0; i < 5; i++)
              EpubRun(
                0,
                0,
                const EpubStyle(),
                image: 'OEBPS/Images/cover.png',
                document: 'OEBPS/Text/$i.xhtml',
              ),
          ],
        ),
      );
      const opening = EpubVisualPosition(
        offset: 0,
        document: 'OEBPS/Text/1.xhtml',
        resource: 'OEBPS/Images/cover.png',
        fraction: .2,
      );
      final positions = <int>[];
      final visualPositions = <EpubVisualPosition?>[];
      final readRanges = <SourceRange>[];
      Widget page(double width, double height, double top) => MaterialApp(
        home: Scaffold(
          body: Align(
            alignment: Alignment.topLeft,
            child: Padding(
              padding: EdgeInsets.only(top: top),
              child: SizedBox(
                width: width,
                height: height,
                child: ContinuousReader(
                  store: store,
                  bookId: 1,
                  chapter: const ChapterEntry('纯图', '', 0, 0),
                  firstOrdinal: 0,
                  lastOrdinal: 0,
                  targetOrdinal: 0,
                  targetOffset: 0,
                  targetVisual: opening,
                  fontSize: 20,
                  onSelection: (_) =>
                      fail('Images cannot select canonical text'),
                  onPosition: positions.add,
                  onVisualPosition: visualPositions.add,
                  onRead: readRanges.addAll,
                  onError: (error) => fail(error),
                ),
              ),
            ),
          ),
        ),
      );
      final reader = find.byType(ContinuousReader);
      EpubSurfaceState surface() =>
          tester.state<EpubSurfaceState>(find.byType(EpubSurface));
      double relativePoint(EpubVisualPosition visual) =>
          surface().pointForAnchor(SourceAnchor(0, 0, visual: visual))!.dy -
          tester.getRect(reader).top;
      try {
        await tester.pumpWidget(page(225.8, 639, 173));
        await waitForRealUi(
          tester,
          () =>
              find.byType(EpubImage).evaluate().length == 5 &&
              (relativePoint(opening) - 28).abs() < .5 &&
              tester
                  .widgetList<RawImage>(find.byType(RawImage))
                  .any((image) => image.image != null),
        );
        final state = tester.state(reader);
        await tester.pumpWidget(page(240.2, 679, 133));
        await waitForRealUi(
          tester,
          () => (relativePoint(opening) - 28).abs() < .5,
        );
        expect(tester.state(reader), same(state));
        expect(visualPositions.last, opening);

        await tester.drag(
          find.byKey(const ValueKey('chapter-scroll')),
          const Offset(0, -90),
        );
        await tester.pumpAndSettle();
        final viewed = surface().anchorAt(tester.getRect(reader).top + 1)!;
        expect(viewed.visual, isNotNull);
        expect(viewed.visual!.sameImage(opening), true);
        expect(viewed.visual!.fraction, greaterThan(opening.fraction));
        expect(
          visualPositions.last!.fraction,
          closeTo(viewed.visual!.fraction, .000001),
        );
        await tester.pumpWidget(page(264.2, 659, 153));
        await waitForRealUi(
          tester,
          () => (relativePoint(viewed.visual!) - 1).abs() < .5,
        );
        await tester.pump(const Duration(seconds: 3));
        expect(tester.state(reader), same(state));
        expect(readRanges, isEmpty);
        expect(positions, everyElement(0));
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await store.close();
        var imagesDone = false;
        waitForEpubImages().then((_) => imagesDone = true);
        await waitForRealUi(
          tester,
          () =>
              imagesDone &&
              PaintingBinding.instance.imageCache.pendingImageCount == 0,
        );
        await tester.runAsync(() => root.delete(recursive: true));
      }
    },
  );

  testWidgets(
    'chapter controls switch actual source ranges and restore chapter identity',
    (tester) async {
      final store = ReaderStore.forTest(NativeDatabase.memory());
      final id = await store.addBook('章节切换', '/novel.txt');
      const a = '第一章 狐狸\n\n这是第一章。\n\n';
      const b = '第二章 地图\n\n这是第二章。\n\n';
      await store.addBlocks(id, [const TextBlock(0, 0, a + b)]);
      await store.setState(id, 'ready');
      await tester.pumpWidget(
        BanduApp(store: store, library: Directory.systemTemp),
      );
      await settleDatabase(tester);
      await tester.tap(find.text('章节切换'));
      await settleDatabase(tester);
      expect(
        tester
            .widget<IconButton>(
              find.byWidgetPredicate(
                (w) => w is IconButton && w.tooltip == '上一章',
              ),
            )
            .onPressed,
        isNull,
      );
      await tester.tap(
        find.byWidgetPredicate((w) => w is IconButton && w.tooltip == '下一章'),
      );
      await settleDatabase(tester);
      expect(
        tester
            .widget<IconButton>(
              find.byWidgetPredicate(
                (w) => w is IconButton && w.tooltip == '下一章',
              ),
            )
            .onPressed,
        isNull,
      );
      final bodies = tester
          .renderObjectList<RenderParagraph>(find.byType(RichText))
          .map((p) => p.text.toPlainText())
          .join();
      expect(bodies, contains('这是第二章'));
      expect(bodies, isNot(contains('这是第一章')));
      await tester.tap(find.byTooltip('返回书架'));
      await settleDatabase(tester);
      expect((await store.readingState(id)).chapterOrdinal, 1);
      await tester.tap(find.text('章节切换'));
      await settleDatabase(tester);
      expect(
        tester
            .widget<IconButton>(
              find.byWidgetPredicate(
                (w) => w is IconButton && w.tooltip == '下一章',
              ),
            )
            .onPressed,
        isNull,
      );
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      await store.close();
    },
  );
}
