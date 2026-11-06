import 'dart:ui' show PointerDeviceKind;

import 'package:bandu_reader/core/epub_presentation.dart';
import 'package:bandu_reader/core/epub_source.dart';
import 'package:bandu_reader/core/markdown_presentation.dart';
import 'package:bandu_reader/core/markdown_resources.dart';
import 'package:bandu_reader/core/read_scope.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/core/text_filter_policy.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/reading_options.dart';
import 'package:bandu_reader/ui/continuous_reader.dart';
import 'package:bandu_reader/ui/epub_surface.dart';
import 'package:bandu_reader/ui/markdown_source_table.dart';
import 'package:bandu_reader/ui/source_highlights.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'helpers/real_ui_wait.dart';

class MissingAssets implements MarkdownAssetAccess {
  @override
  Future<MarkdownAsset> load(String target) async =>
      MarkdownAsset(target, notice: '本地图片暂不可用');

  @override
  Future<void> replace(
    String target,
    String filename,
    Stream<List<int>> source, {
    bool Function()? cancelled,
  }) async => throw UnimplementedError();
}

ReadingWindow sourceWindow(
  String text, {
  int book = 1,
  List<TextFilterRule> rules = const [],
}) {
  final overlay = MarkdownPresentation().add(text, 0);
  return ReadingWindow(
    book,
    [TextBlock(0, 0, text)],
    presentation: overlay.runs,
    markupHidden: overlay.syntax,
    markdownBlocks: overlay.blocks,
    hidden: TextFilterPolicy(rules).hidden(text),
  );
}

String cellName(int row, int column) =>
    'R${row.toString().padLeft(3, '0')}C${column.toString().padLeft(2, '0')}';
String sourceTable({int rows = 200, int columns = 20}) => [
  '| ${List.generate(columns, (c) => 'H$c').join(' | ')} |',
  '| ${List.filled(columns, '---').join(' | ')} |',
  for (var row = 0; row < rows; row++)
    '| ${List.generate(columns, (column) => cellName(row, column)).join(' | ')} |',
].join('\n');

RenderParagraph paragraph(WidgetTester tester, String text) => tester
    .renderObjectList<RenderParagraph>(find.byType(RichText))
    .firstWhere((p) => p.text.toPlainText().replaceAll('\u200b', '') == text);

bool hasBold(InlineSpan span) =>
    span is TextSpan &&
    (span.style?.fontWeight == FontWeight.bold ||
        (span.children?.any(hasBold) ?? false));

void main() {
  for (final continuous in [false, true]) {
    testWidgets(
      '${continuous ? 'continuous' : 'standalone'} table rejects a disjoint displayed selection without changing canonical source or strict scope',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(500, 850));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        final text = sourceTable(rows: 5, columns: 8);
        final start = text.indexOf(cellName(0, 0));
        final end = text.indexOf(cellName(1, 0)) + 7;
        final store = ReaderStore.forTest(NativeDatabase.memory());
        final id = (await tester.runAsync(
          () => store.addBook('离散列选区', '/owned.md'),
        ))!;
        await tester.runAsync(() async {
          await store.addBlocks(id, [TextBlock(0, 0, text)]);
          await store.setState(id, 'ready');
          await store.ensureMarkdownPresentation((await store.books()).single);
        });
        SourceSelection? chosen;
        final errors = <String>[], rejected = <String>[];
        final partial = <SourceSelection?>[];
        String? copied;
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          (call) async {
            if (call.method == 'Clipboard.setData') {
              copied = (call.arguments as Map)['text'] as String;
            }
            if (call.method == 'Clipboard.hasStrings') {
              return {'value': copied != null};
            }
            return null;
          },
        );
        addTearDown(() {
          tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
            SystemChannels.platform,
            null,
          );
        });
        void reject(String message) {
          rejected.add(message);
          chosen = null;
        }

        await tester.pumpWidget(
          MaterialApp(
            theme: ThemeData(platform: TargetPlatform.windows),
            home: Scaffold(
              body: continuous
                  ? ContinuousReader(
                      store: store,
                      bookId: id,
                      chapter: ChapterEntry('正文', '', 0, text.length),
                      firstOrdinal: 0,
                      lastOrdinal: 0,
                      targetOrdinal: 0,
                      targetOffset: 0,
                      fontSize: 16,
                      options: const ReadingOptions(margin: 16),
                      onSelection: (source) => chosen = source,
                      onSelectionRejected: reject,
                      onPosition: (_) {},
                      onError: errors.add,
                    )
                  : EpubSurface(
                      window: sourceWindow(text, book: id),
                      fontSize: 16,
                      options: const ReadingOptions(margin: 16),
                      onSelection: (source) => chosen = source,
                      onSelectionRejected: reject,
                      onPartialSelection: partial.add,
                    ),
            ),
          ),
        );
        await waitForRealUi(
          tester,
          () => find.byType(Table).evaluate().isNotEmpty,
        );
        await tester.pumpAndSettle();
        final surface = tester.state<EpubSurfaceState>(
          find.byType(EpubSurface).first,
        );
        expect(surface.crossesUnshownTableCells(SourceRange(start, end)), true);
        final first = paragraph(tester, cellName(0, 0));
        final next = paragraph(tester, cellName(1, 0));
        Offset point(RenderParagraph paragraph, int offset) =>
            paragraph.localToGlobal(
              paragraph.getOffsetForCaret(
                TextPosition(offset: offset),
                Rect.zero,
              ),
            ) +
            const Offset(0, 10);
        Future<void> drag(Offset from, Offset to) async {
          final gesture = await tester.startGesture(
            from,
            kind: PointerDeviceKind.mouse,
          );
          await tester.pump(const Duration(milliseconds: 30));
          await gesture.moveTo(to);
          await tester.pump(const Duration(milliseconds: 40));
          await gesture.up();
          await tester.pumpAndSettle();
        }

        await drag(point(first, 0), point(first, 7));
        await waitForRealUi(tester, () => chosen != null);
        expect(chosen!.start, start);
        expect(chosen!.end, start + 7);
        expect(chosen!.text, cellName(0, 0));
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pump();
        expect(copied, cellName(0, 0));
        copied = null;
        await drag(point(first, 0), point(next, 7));
        expect(rejected, contains(EpubSurfaceState.tableSelectionWarning));
        expect(chosen, isNull);
        if (continuous) {
          expect(errors, contains(EpubSurfaceState.tableSelectionWarning));
        } else {
          expect(partial.last, isNull);
        }
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pump();
        expect(copied, isNull);
        final raw = (await tester.runAsync(
          () => store.selection(id, start, end),
        ))!;
        expect(raw.start, start);
        expect(raw.end, end);
        expect(raw.text, text.substring(start, end));
        expect(raw.hidden, isEmpty);
        expect(
          (await tester.runAsync(() => store.projectSource(raw)))!.text,
          raw.text,
        );
        final visible = surface.visibleRanges(
          const Rect.fromLTRB(-10000, -10000, 10000, 10000),
        );
        final missing = text.indexOf(cellName(0, 7));
        expect(coversRange(visible, SourceRange(missing, missing + 7)), false);
        expect(
          await tester.runAsync(
            () => store.permitsSource(
              id,
              SourceRange(start, end),
              visible: visible,
              position: 0,
            ),
          ),
          false,
        );
        expect((await tester.runAsync(store.usageTotals))!.attempts, 0);
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.runAsync(store.close);
      },
    );
  }

  testWidgets(
    'manual chapter starting inside image alt never exposes image syntax as body',
    (tester) async {
      const text = '![未读结局只是图片说明](local.png)\n\n- 真正正文仍然可读。';
      final overlay = MarkdownPresentation().add(text, 0);
      final image = overlay.images.single;
      final cut = text.indexOf('未读') + 1;
      final key = GlobalKey<EpubSurfaceState>();
      final window = ReadingWindow(
        1,
        [TextBlock(0, cut, text.substring(cut))],
        presentation: [
          ...overlay.runs,
          EpubRun(
            image.start,
            image.end,
            const EpubStyle(),
            image: image.target,
          ),
        ],
        markdownResources: MissingAssets(),
        markdownBlocks: overlay.blocks,
        markupHidden: overlay.syntax,
      );
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: EpubSurface(
              key: key,
              window: window,
              fontSize: 18,
              options: const ReadingOptions(margin: 16),
              onSelection: (_) {},
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final ranges = key.currentState!.visibleRanges(
        const Rect.fromLTRB(-10000, -10000, 10000, 10000),
      );
      expect(ranges, isNotEmpty);
      expect(ranges.every((range) => range.start >= image.end), true);
      final body = text.indexOf('真正正文');
      expect(coversRange(ranges, SourceRange(body, body + 8)), true);
      final rendered = tester
          .widgetList<RichText>(find.byType(RichText))
          .map((widget) => widget.text.toPlainText())
          .join('\n');
      expect(rendered, isNot(contains('读结局只是图片说明')));
      expect(rendered, isNot(contains('local.png')));
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  for (final size in [
    const Size(320, 680),
    const Size(852, 393),
    const Size(1280, 800),
  ]) {
    testWidgets(
      'imported source renders quotes, ordered/unordered lists and aligned table at$size',
      (tester) async {
        await tester.binding.setSurfaceSize(size);
        addTearDown(() => tester.binding.setSurfaceSize(null));
        const text =
            '> 引用原文\n> - 组合列表\n\n1. 有序项目\n- 普通项目\n\n| 名称 | 依据 |\n| :--- | ---: |\n| 银狐 | 地图 |\n';
        final window = sourceWindow(text);
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: EpubSurface(
                window: window,
                fontSize: 18,
                options: const ReadingOptions(margin: 16),
                onSelection: (_) {},
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.byType(MarkdownSourceTable), findsOneWidget);
        expect(find.byType(Table), findsOneWidget);
        expect(find.byKey(const ValueKey('markdown-quote-0')), findsOneWidget);
        final rendered = tester
            .widgetList<RichText>(find.byType(RichText))
            .map((w) => w.text.toPlainText().replaceAll('\u200b', ''))
            .join('\n');
        expect(rendered, contains('• 组合列表'));
        expect(rendered, contains('1. 有序项目'));
        expect(rendered, contains('• 普通项目'));
        expect(rendered, isNot(contains('> 引用')));
        expect(rendered, isNot(contains('| 银狐')));
        expect(rendered, isNot(contains('---')));
        final heading = paragraph(tester, '名称');
        final evidence = paragraph(tester, '地图');
        expect(hasBold(heading.text), true);
        expect(evidence.textAlign, TextAlign.right);
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );
  }

  testWidgets(
    'a real mouse cell selection retains exact UTF16 source and saved highlights/filter geometry',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(900, 700));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      const text = '| 角色 | 证据 |\n| --- | --- |\n| 银狐🦊看见广告。 | 旅人等待。 |\n';
      final start = text.indexOf('银狐');
      final window = sourceWindow(text, rules: [const TextFilterRule('广告')]);
      final key = GlobalKey<EpubSurfaceState>();
      final selections = <SourceSelection>[];
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: EpubSurface(
              key: key,
              window: window,
              fontSize: 20,
              options: const ReadingOptions(margin: 16),
              savedHighlights: [SourceRange(start, start + 4)],
              onSelection: selections.add,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final p = paragraph(tester, '银狐🦊看见。');
      Offset point(int offset) =>
          p.localToGlobal(
            p.getOffsetForCaret(TextPosition(offset: offset), Rect.zero),
          ) +
          const Offset(0, 12);
      final gesture = await tester.startGesture(
        point(0),
        kind: PointerDeviceKind.mouse,
      );
      await gesture.moveTo(point(4));
      await tester.pump(const Duration(milliseconds: 40));
      await gesture.up();
      await tester.pumpAndSettle();
      expect(selections, isNotEmpty);
      expect(selections.last.start, start);
      expect(selections.last.end, start + 4);
      expect(selections.last.text, '银狐🦊');
      final viewport = tester.getRect(
        find.byKey(const ValueKey('epub-scroll')),
      );
      final visible = key.currentState!.visibleRanges(viewport);
      expect(coversRange(visible, SourceRange(start, start + 4)), true);
      final filtered = text.indexOf('广告');
      expect(coversRange(visible, SourceRange(filtered, filtered + 2)), false);
      final painters = tester
          .widgetList<CustomPaint>(find.byType(CustomPaint))
          .map((w) => w.painter)
          .whereType<SourceHighlightPainter>();
      expect(painters.any((p) => p.paintedRectangles > 0), true);
      final other = paragraph(tester, '旅人等待。');
      final end =
          other.localToGlobal(
            other.getOffsetForCaret(const TextPosition(offset: 4), Rect.zero),
          ) +
          const Offset(0, 12);
      final across = await tester.startGesture(
        point(0),
        kind: PointerDeviceKind.mouse,
      );
      await across.moveTo(end);
      await tester.pump(const Duration(milliseconds: 40));
      await across.up();
      await tester.pumpAndSettle();
      final otherStart = text.indexOf('旅人');
      expect(selections.last.start, start);
      expect(selections.last.end, otherStart + 4);
      expect(selections.last.text, text.substring(start, otherStart + 4));
      expect(selections.last.displayText, isNot(contains('广告')));
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'large table only mounts a bounded slice, and paging cannot grant unseen cells',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(500, 850));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final text = sourceTable(), window = sourceWindow(text);
      final key = GlobalKey<EpubSurfaceState>();
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: EpubSurface(
              key: key,
              window: window,
              fontSize: 16,
              options: const ReadingOptions(margin: 16),
              onSelection: (_) {},
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final table = tester.widget<Table>(find.byType(Table));
      expect(
        table.children.length,
        lessThanOrEqualTo(MarkdownSourceTable.maxRows),
      );
      expect(
        table.children.every(
          (r) => r.children.length <= MarkdownSourceTable.maxColumns,
        ),
        true,
      );
      final allMounted = key.currentState!.visibleRanges(
        const Rect.fromLTRB(-100000, -100000, 100000, 100000),
      );
      final unseenRow = text.indexOf(cellName(80, 0));
      final unseenColumn = text.indexOf(cellName(0, 15));
      expect(
        coversRange(allMounted, SourceRange(unseenRow, unseenRow + 7)),
        false,
      );
      expect(
        coversRange(allMounted, SourceRange(unseenColumn, unseenColumn + 7)),
        false,
      );
      expect(paragraph(tester, cellName(0, 0)).hasSize, true);
      expect(key.currentState!.pointForSource(0), isNotNull);
      expect(
        key.currentState!.pointForSource(text.length),
        isNull,
        reason: 'An end anchor must not jump across unmounted source rows',
      );
      await tester.tap(find.byTooltip('下一组表格行'));
      await tester.pumpAndSettle();
      final after = key.currentState!.visibleRanges(
        const Rect.fromLTRB(-100000, -100000, 100000, 100000),
      );
      final displayed = text.indexOf(cellName(15, 0));
      expect(coversRange(after, SourceRange(displayed, displayed + 7)), true);
      expect(
        coversRange(
          after,
          SourceRange(
            text.indexOf(cellName(0, 0)),
            text.indexOf(cellName(0, 0)) + 7,
          ),
        ),
        false,
      );
      expect(coversRange(after, SourceRange(unseenRow, unseenRow + 7)), false);
      final store = ReaderStore.forTest(NativeDatabase.memory());
      try {
        final id = (await tester.runAsync(
          () => store.addBook('表格权限', '/owned.md'),
        ))!;
        await tester.runAsync(
          () => store.addBlocks(id, [TextBlock(0, 0, text)]),
        );
        expect(
          await tester.runAsync(
            () => store.permitsSource(
              id,
              SourceRange(unseenRow, unseenRow + 7),
              visible: after,
              position: 0,
            ),
          ),
          false,
        );
        expect(
          await tester.runAsync(
            () => store.permitsSource(
              id,
              SourceRange(displayed, displayed + 7),
              visible: after,
              position: 0,
            ),
          ),
          true,
        );
        expect(
          (await tester.runAsync(() => store.readStatistics(id)))!.units,
          0,
        );
      } finally {
        await tester.runAsync(store.close);
      }
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'canonical highlight and reopen anchor reveal their actual row and column slice',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(500, 600));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final text = sourceTable(), window = sourceWindow(text);
      final key = GlobalKey<EpubSurfaceState>();
      final target = text.indexOf(cellName(150, 18));
      Widget app({SourceSelection? highlight}) => MaterialApp(
        home: Scaffold(
          body: EpubSurface(
            key: key,
            window: window,
            fontSize: 16,
            options: const ReadingOptions(margin: 16),
            initialOffset: target,
            highlight: highlight,
            onSelection: (_) {},
          ),
        ),
      );
      await tester.pumpWidget(app());
      await tester.pumpAndSettle();
      final viewport = tester.getRect(
        find.byKey(const ValueKey('epub-scroll')),
      );
      expect(paragraph(tester, cellName(150, 18)).hasSize, true);
      expect(key.currentState!.pointForSource(target), isNotNull);
      expect(
        coversRange(
          key.currentState!.visibleRanges(viewport),
          SourceRange(target, target + 7),
        ),
        true,
      );
      final next = text.indexOf(cellName(20, 1));
      await tester.pumpWidget(
        app(highlight: SourceSelection(1, next, next + 7, cellName(20, 1))),
      );
      await tester.pumpAndSettle();
      expect(paragraph(tester, cellName(20, 1)).hasSize, true);
      expect(
        coversRange(
          key.currentState!.visibleRanges(viewport),
          SourceRange(next, next + 7),
        ),
        true,
      );
      expect(
        coversRange(
          key.currentState!.visibleRanges(viewport),
          SourceRange(target, target + 7),
        ),
        false,
      );
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'continuous source anchor can reopen inside a later table slice without reading skipped rows',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(600, 750));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final store = ReaderStore.forTest(NativeDatabase.memory());
      final text = sourceTable(rows: 80, columns: 5);
      final id = (await tester.runAsync(
        () => store.addBook('表格续读', '/owned.md'),
      ))!;
      final assembler = BlockAssembler();
      final blocks = [...assembler.add(text), ...assembler.finish()];
      await tester.runAsync(() async {
        await store.addBlocks(id, blocks);
        await store.setState(id, 'ready');
        await store.ensureMarkdownPresentation((await store.books()).single);
      });
      final offset = text.indexOf(cellName(50, 3));
      final ordinal = blocks.lastWhere((b) => b.start <= offset).ordinal;
      final visible = <List<SourceRange>>[],
          read = <List<SourceRange>>[],
          errors = <String>[];
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ContinuousReader(
              store: store,
              bookId: id,
              chapter: ChapterEntry('正文', '', 0, text.length),
              firstOrdinal: 0,
              lastOrdinal: blocks.length - 1,
              targetOrdinal: ordinal,
              targetOffset: offset,
              fontSize: 16,
              options: const ReadingOptions(margin: 16),
              onSelection: (_) {},
              onPosition: (_) {},
              onError: errors.add,
              onVisible: visible.add,
              onRead: read.add,
            ),
          ),
        ),
      );
      await waitForRealUi(
        tester,
        () => visible.any(
          (ranges) => coversRange(ranges, SourceRange(offset, offset + 7)),
        ),
      );
      await tester.pump(const Duration(seconds: 2));
      expect(
        read.any(
          (ranges) => coversRange(ranges, SourceRange(offset, offset + 7)),
        ),
        true,
      );
      final skipped = text.indexOf(cellName(0, 0));
      expect(
        read.any(
          (ranges) => coversRange(ranges, SourceRange(skipped, skipped + 7)),
        ),
        false,
      );
      expect(errors, isEmpty);
      expect((await tester.runAsync(store.usageTotals))!.attempts, 0);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(store.close);
    },
  );
}
