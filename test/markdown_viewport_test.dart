import 'dart:io';
import 'dart:ui' show PointerDeviceKind;

import 'package:bandu_reader/ai/chat_client.dart';
import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/core/read_scope.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/core/epub_source.dart';
import 'package:bandu_reader/core/epub_presentation.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/main.dart';
import 'package:bandu_reader/ui/ai_markdown.dart';
import 'package:bandu_reader/ui/continuous_reader.dart';
import 'package:bandu_reader/ui/epub_surface.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'ai_repository_test.dart' show MemoryVault, FakeRequest;
import 'reading_workflow_test.dart' show settleDatabase;

const markdownSample = '''## 情节与动机

这是**关键事实**，也有 *推测* 和 ~~旧说法~~。

> 依据：“狐狸回头看了一眼。”

1. 第一步
2. 第二步

- 角色
- 关系

| 人物 | 事实 | 推测 | 依据 |
| --- | --- | --- | --- |
| 狐狸 | 回头 | 警觉 | 选文 |

```python
print("a very long unbroken line that should scroll horizontally instead of overflow 1234567890")
```

![不会自动下载](https://example.invalid/never-load.png)

[链接](https://example.com/source)
''';

void main() {
  testWidgets(
    'image alt metadata cannot become visible novel text or read scope',
    (tester) async {
      const text = '前文。\n\n[图片：尚未显示的结局]\n\n后文。';
      final start = text.indexOf('[图片'), end = text.indexOf(']') + 1;
      final key = GlobalKey<EpubSurfaceState>();
      final window = ReadingWindow(
        1,
        [const TextBlock(0, 0, text)],
        epubPath: '/missing.epub',
        presentation: [
          EpubRun(start, end, const EpubStyle(), image: '../blocked.png'),
        ],
      );
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: SelectionArea(
                child: EpubSurface(
                  key: key,
                  window: window,
                  fontSize: 20,
                  embedded: true,
                  onSelection: (_) {},
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final ranges = key.currentState!.visibleRanges(
        const Rect.fromLTRB(-10000, -10000, 10000, 10000),
      );
      expect(ranges.length, 2);
      final visibleText = ranges
          .map((r) => text.substring(r.start, r.end))
          .join();
      expect(visibleText, contains('前文。'));
      expect(visibleText, contains('后文。'));
      expect(visibleText, isNot(contains('尚未显示的结局')));
      expect(ranges.every((r) => r.end <= start || r.start >= end), true);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
  testWidgets('rendered Markdown keeps mouse selection and copies plain text', (
    tester,
  ) async {
    String? copied;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') {
          copied = (call.arguments as Map)['text'] as String;
        }
        if (call.method == 'Clipboard.getData') return {'text': copied ?? ''};
        return null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      ),
    );
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: Padding(
            padding: EdgeInsets.all(24),
            child: AiMarkdown(data: '## 标题\n\n可以选择**重点文字**并复制。'),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final paragraph = tester
        .renderObjectList<RenderParagraph>(find.byType(RichText))
        .firstWhere((p) => p.text.toPlainText() == '可以选择重点文字并复制。');
    final begin =
        paragraph.localToGlobal(
          paragraph.getOffsetForCaret(const TextPosition(offset: 0), Rect.zero),
        ) +
        const Offset(0, 8);
    final end =
        paragraph.localToGlobal(
          paragraph.getOffsetForCaret(const TextPosition(offset: 8), Rect.zero),
        ) +
        const Offset(0, 8);
    final gesture = await tester.startGesture(
      begin,
      kind: PointerDeviceKind.mouse,
    );
    await tester.pump();
    await gesture.moveTo(end);
    await tester.pump();
    await gesture.up();
    await tester.pumpAndSettle();
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pump();
    expect(copied, '可以选择重点文字');
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });
  for (final size in [
    const Size(320, 680),
    const Size(852, 393),
    const Size(800, 1280),
    const Size(1280, 800),
  ]) {
    testWidgets('Markdown streaming, rich styles and wide tables fit $size', (
      tester,
    ) async {
      await tester.binding.setSurfaceSize(size);
      addTearDown(() => tester.binding.setSurfaceSize(null));
      Widget app(String text) => MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: SizedBox(
              width: size.width < 850 ? size.width : 340,
              child: AiMarkdown(data: text),
            ),
          ),
        ),
      );
      for (final chunk in [
        '## 标',
        '**正在',
        '> 引用\n\n```python\nprint(',
        markdownSample,
      ]) {
        await tester.pumpWidget(app(chunk));
        await tester.pump();
        expect(tester.takeException(), isNull);
      }
      expect(find.byType(Image), findsNothing);
      expect(find.byType(Table), findsOneWidget);
      final texts = tester
          .widgetList<RichText>(find.byType(RichText))
          .map((w) => w.text.toPlainText())
          .join('\n');
      expect(texts, contains('关键事实'));
      expect(texts, isNot(contains('**关键事实**')));
      expect(texts, contains('[图片：不会自动下载]'));
      expect(find.byType(SelectionArea), findsOneWidget);
      final horizontal = tester
          .widgetList<SingleChildScrollView>(find.byType(SingleChildScrollView))
          .where((w) => w.scrollDirection == Axis.horizontal);
      expect(horizontal.length, greaterThanOrEqualTo(2));
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  testWidgets(
    'visible ranges exclude cached text and clipped graphemes; scrolling and route hiding reset dwell',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(500, 300));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final store = ReaderStore.forTest(NativeDatabase.memory());
      final book = await store.addBook('视口', '/a.txt');
      final text = '正文👩‍🔬狐狸回头看。' * 500;
      await store.addBlocks(book, [TextBlock(0, 0, text)]);
      var active = true;
      List<SourceRange> visible = [];
      final read = <List<SourceRange>>[];
      Widget app() => MaterialApp(
        home: Scaffold(
          body: ContinuousReader(
            store: store,
            bookId: book,
            chapter: ChapterEntry('正文', '', 0, text.length),
            firstOrdinal: 0,
            lastOrdinal: 0,
            targetOrdinal: 0,
            targetOffset: 0,
            fontSize: 20,
            active: active,
            onSelection: (_) {},
            onPosition: (_) {},
            onError: (e) => fail(e),
            onVisible: (v) => visible = v,
            onRead: read.add,
          ),
        ),
      );
      await tester.pumpWidget(app());
      await settleDatabase(tester);
      expect(visible, isNotEmpty);
      expect(visible.last.end, lessThan(text.length ~/ 4));
      final viewport = tester.getRect(
        find.byKey(const ValueKey('chapter-scroll')),
      );
      final range = visible.first;
      final span = tester
          .renderObjectList<RenderParagraph>(find.byType(RichText))
          .firstWhere((p) => p.text.toPlainText().contains('狐狸'));
      for (final box in span.getBoxesForSelection(
        TextSelection(baseOffset: range.start, extentOffset: range.end),
      )) {
        final rect = box.toRect().shift(span.localToGlobal(Offset.zero));
        expect(rect.top, greaterThanOrEqualTo(viewport.top));
        expect(rect.bottom, lessThanOrEqualTo(viewport.bottom));
      }
      await tester.pump(const Duration(seconds: 2));
      expect(read.length, 1);
      final scroll = tester
          .widget<CustomScrollView>(
            find.byKey(const ValueKey('chapter-scroll')),
          )
          .controller!;
      scroll.jumpTo(scroll.offset + 1500);
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      active = false;
      await tester.pumpWidget(app());
      await tester.pump(const Duration(seconds: 3));
      expect(read.length, 1);
      active = true;
      await tester.pumpWidget(app());
      await tester.pump();
      await tester.pump(const Duration(seconds: 2));
      expect(read.length, 2);
      expect(read.last.first.start, greaterThan(read.first.last.end));
      // Mobile can suspend frames before active=false is rendered. Resume must
      // still start a fresh dwell, even when no intermediate frame was built.
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 1999));
      expect(read.length, 2);
      await tester.pump(const Duration(milliseconds: 1));
      expect(read.length, 3);
      await tester.pumpWidget(const SizedBox.shrink());
      await store.close();
    },
  );

  testWidgets(
    'current-screen button sends canonical visible text without a selection; covered reader does not mark reads',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final store = ReaderStore.forTest(NativeDatabase.memory());
      final book = await store.addBook('原创测试', '/a.txt');
      final text = '狐狸走过石桥。\n\n小河映着月亮。\n\n' * 1000;
      await store.addBlocks(book, [TextBlock(0, 0, text)]);
      await store.setState(book, 'ready');
      final repository = AiRepository(store);
      const profile = ApiProfile(
        id: 'a',
        name: '测试',
        baseUrl: 'https://example.com',
        model: 'm',
        isDefault: true,
      );
      await repository.saveProfile(profile);
      final vault = MemoryVault()..values['a'] = 'synthetic-key';
      await tester.pumpWidget(
        BanduApp(
          store: store,
          library: Directory.systemTemp,
          vault: vault,
          requestFactory: () => FakeRequest(
            Stream.fromIterable([
              const ChatEvent(text: markdownSample),
              const ChatEvent(finish: 'stop'),
            ]),
          ),
        ),
      );
      await settleDatabase(tester);
      await tester.tap(find.text('原创测试'));
      await settleDatabase(tester);
      await tester.tap(find.byKey(const ValueKey('explain-visible')));
      await settleDatabase(tester);
      final answer = (await tester.runAsync(() => repository.history(book)))!
          .single;
      expect(answer.source.start, greaterThanOrEqualTo(0));
      expect(answer.source.end, lessThan(text.length ~/ 4));
      expect(
        answer.source.text,
        text.substring(answer.source.start, answer.source.end),
      );
      expect(answer.source.text, contains('狐狸走过石桥'));
      expect(answer.source.text, contains('小河映着月亮'));
      expect(answer.content, markdownSample);
      expect(answer.status, 'complete');
      expect(find.byType(AiMarkdown), findsOneWidget);
      await tester.pump(const Duration(seconds: 2));
      final before = await tester.runAsync(
        () => store.readRanges(book, 0, text.length),
      );
      expect(before, isNotEmpty);
      final scroll = tester
          .widget<CustomScrollView>(
            find.byKey(const ValueKey('chapter-scroll')),
          )
          .controller!;
      scroll.jumpTo(scroll.offset + 2200);
      await tester.pump();
      await tester.tap(find.byTooltip('本书伴读设置'));
      await tester.pump();
      await tester.pump(const Duration(seconds: 3));
      final after = await tester.runAsync(
        () => store.readRanges(book, 0, text.length),
      );
      expect(after, before);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      await store.close();
    },
  );
}
