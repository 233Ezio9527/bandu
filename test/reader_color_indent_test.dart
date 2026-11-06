import 'dart:ui' show PointerDeviceKind;

import 'package:bandu_reader/core/epub_presentation.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/reading_options.dart';
import 'package:bandu_reader/ui/epub_surface.dart';
import 'package:bandu_reader/ui/reading_canvas.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('changing indentation keeps a scrolled canonical location', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(600, 500));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final text = List.generate(70, (i) => '第 $i 段，旅人在河边查看旧地图。').join('\n\n');
    final window = ReadingWindow(4, [TextBlock(0, 0, text)]);
    Widget app(int indent) => MaterialApp(
      home: Scaffold(
        body: EpubSurface(
          window: window,
          fontSize: 20,
          options: ReadingOptions(firstLineIndent: indent),
          onSelection: (_) {},
        ),
      ),
    );
    await tester.pumpWidget(app(0));
    await tester.pumpAndSettle();
    await tester.drag(
      find.byKey(const ValueKey('epub-scroll')),
      const Offset(0, -600),
    );
    await tester.pumpAndSettle();
    final scroll = tester.state<ScrollableState>(find.byType(Scrollable).first);
    expect(scroll.position.pixels, greaterThan(300));
    await tester.pumpWidget(app(2));
    await tester.pumpAndSettle();
    expect(
      tester
          .state<ScrollableState>(find.byType(Scrollable).first)
          .position
          .pixels,
      greaterThan(300),
    );
    expect(window.text, text);
    expect(tester.takeException(), isNull);
  });
  for (final reverse in [false, true]) {
    testWidgets(
      'custom indent and night colors preserve ${reverse ? 'reverse' : 'forward'} cross-paragraph selection',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(900, 700));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        const text = '同样文字在第一段。\n\n同样文字在第二段。\n\n';
        final second = text.indexOf('同样文字在第二');
        final window = ReadingWindow(
          3,
          [const TextBlock(0, 1000, text)],
          presentation: [
            EpubRun(
              1000,
              1000 + text.length,
              const EpubStyle(indent: 1, color: 0xffc00000),
            ),
          ],
        );
        SourceSelection? chosen;
        Widget app(ReadingOptions options) => MaterialApp(
          theme: ThemeData(
            platform: TargetPlatform.windows,
            scaffoldBackgroundColor: const Color(0xfffafafa),
          ),
          home: Scaffold(
            body: EpubSurface(
              window: window,
              fontSize: 20,
              options: options,
              onSelection: (selection) => chosen = selection,
            ),
          ),
        );
        await tester.pumpWidget(
          app(
            const ReadingOptions(
              firstLineIndent: 3,
              foreground: 0xffdfe4e0,
              background: 0xff181c20,
            ),
          ),
        );
        await tester.pumpAndSettle();
        List<RenderParagraph> paragraphs() => tester
            .renderObjectList<RenderParagraph>(find.byType(RichText))
            .where((r) => r.text.toPlainText().contains('同样文字'))
            .toList();
        final rows = paragraphs();
        expect(rows, hasLength(2));
        expect(
          rows.every(
            (r) => r.text.toPlainText().startsWith('\u2003\u2003\u2003'),
          ),
          true,
        );
        final leaf =
            ((rows.first.text as TextSpan).children!.single as TextSpan)
                    .children!
                    .last
                as TextSpan;
        expect(leaf.style!.color, const Color(0xffdfe4e0));
        expect(
          tester
              .widget<ColoredBox>(
                find
                    .descendant(
                      of: find.byType(ReadingCanvas),
                      matching: find.byType(ColoredBox),
                    )
                    .first,
              )
              .color,
          const Color(0xff181c20),
        );
        Offset point(RenderParagraph p, int offset) => p.localToGlobal(
          p.getOffsetForCaret(TextPosition(offset: offset), Rect.zero) +
              const Offset(0, 12),
        );
        final a = point(rows.first, 5), b = point(rows.last, 9);
        final gesture = await tester.startGesture(
          reverse ? b : a,
          kind: PointerDeviceKind.mouse,
        );
        await tester.pump(const Duration(milliseconds: 30));
        await gesture.moveTo(reverse ? a : b);
        await tester.pump();
        await gesture.up();
        await tester.pumpAndSettle();
        expect(chosen, isNotNull);
        expect(chosen!.start, 1002);
        expect(chosen!.end, 1000 + second + 6);
        expect(chosen!.text, text.substring(2, second + 6));
        await tester.pumpWidget(app(const ReadingOptions(firstLineIndent: 0)));
        await tester.pumpAndSettle();
        expect(
          identical(paragraphs().first, rows.first),
          true,
          reason: 'Cosmetic indentation must retain paragraph roots for accessibility',
        );
        expect(
          paragraphs().every((r) => !r.text.toPlainText().startsWith('\u2003')),
          true,
        );
        final reset =
            ((paragraphs().first.text as TextSpan).children!.single as TextSpan)
                    .children!
                    .last
                as TextSpan;
        expect(reset.style!.color, const Color(0xffc00000));
        expect(chosen!.text, text.substring(2, second + 6));
        expect(window.text, text);
        expect(tester.takeException(), isNull);
      },
    );
  }
}
