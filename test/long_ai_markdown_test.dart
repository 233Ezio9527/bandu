import 'package:bandu_reader/ui/ai_markdown.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';

String longAnswer(int count) => List.generate(
  count,
  (i) => '### 段落 $i\n\n这是第 $i 段**重点**内容，保留完整 Markdown。',
).join('\n\n');

Widget app(String data) => MaterialApp(
  home: Scaffold(
    body: SingleChildScrollView(child: AiMarkdown(data: data)),
  ),
);

void main() {
  for (final size in [
    const Size(393, 852),
    const Size(852, 393),
    const Size(800, 1280),
    const Size(1280, 800),
  ]) {
    testWidgets('long answer lays out a viewport and keeps the tail at $size', (
      tester,
    ) async {
      await tester.binding.setSurfaceSize(size);
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final data = longAnswer(80);
      await tester.pumpWidget(app(data));
      await tester.pumpAndSettle();
      final paragraphs = tester.renderObjectList<RenderParagraph>(
        find.byType(RichText),
      );
      expect(paragraphs.length, lessThan(40));
      expect(find.text('长回答可在下方区域滚动阅读'), findsOneWidget);
      expect(tester.widget<AiMarkdown>(find.byType(AiMarkdown)).data, data);
      expect(find.byType(Image), findsNothing);
      final scrollable = find
          .descendant(
            of: find.byType(AiMarkdown),
            matching: find.byType(Scrollable),
          )
          .first;
      await tester.scrollUntilVisible(
        find.text('段落 79', findRichText: true),
        500,
        scrollable: scrollable,
        maxScrolls: 100,
      );
      expect(find.text('段落 79', findRichText: true), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  testWidgets('streaming follows new output, upward reading pauses following', (
    tester,
  ) async {
    await tester.pumpWidget(app(longAnswer(80)));
    await tester.pumpAndSettle();
    final list = tester.widget<ListView>(find.byType(ListView));
    final controller = list.controller!;
    await tester.pumpWidget(app('${longAnswer(80)}\n\n新增输出'));
    await tester.pumpAndSettle();
    expect(controller.offset, greaterThan(1000));
    final scrollable = find
        .descendant(
          of: find.byType(AiMarkdown),
          matching: find.byType(Scrollable),
        )
        .first;
    await tester.drag(scrollable, const Offset(0, 220));
    await tester.pumpAndSettle();
    final paused = controller.offset;
    await tester.pumpWidget(app('${longAnswer(80)}\n\n新增输出\n\n继续输出'));
    await tester.pumpAndSettle();
    expect(controller.offset, closeTo(paused, 1));
    final latest = find.text('回到回答末尾');
    expect(latest, findsOneWidget);
    await tester.tap(latest);
    await tester.pumpAndSettle();
    expect(controller.position.extentAfter, lessThan(2));
    expect(latest, findsNothing);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
