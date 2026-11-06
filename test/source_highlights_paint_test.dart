import 'package:bandu_reader/core/read_scope.dart';
import 'package:bandu_reader/ui/source_highlights.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('filtered zero-width source characters do not draw a mark', (
    tester,
  ) async {
    final key = GlobalKey();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SourceHighlights(
            textKey: key,
            sourceStart: 100,
            prefixLength: 0,
            ranges: const [SourceRange(101, 103)],
            child: RichText(
              key: key,
              text: const TextSpan(
                text: 'A\u200b\u200bB',
                style: TextStyle(fontSize: 20),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(
      tester
          .widgetList<CustomPaint>(find.byType(CustomPaint))
          .map((w) => w.painter)
          .whereType<SourceHighlightPainter>()
          .single
          .paintedRectangles,
      0,
    );
  });
  for (final direction in [TextDirection.ltr, TextDirection.rtl]) {
    testWidgets(
      'saved marks paint existing geometry without fragmenting text on $direction',
      (tester) async {
        final textKey = GlobalKey();
        final ranges = List.generate(
          500,
          (i) => SourceRange(4096 + i * 3, 4097 + i * 3),
        );
        Widget app(List<SourceRange> marks, double font) => MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: SizedBox(
                width: 280,
                child: SourceHighlights(
                  textKey: textKey,
                  sourceStart: 4096,
                  prefixLength: 2,
                  ranges: marks,
                  child: RichText(
                    key: textKey,
                    textDirection: direction,
                    textAlign: TextAlign.center,
                    text: TextSpan(
                      text: '\u2003\u2003${'正文测试。' * 400}',
                      style: TextStyle(
                        fontSize: font,
                        height: 1.8,
                        color: Colors.black,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpWidget(app(const [], 20));
        await tester.pumpAndSettle();
        final paragraph =
            textKey.currentContext!.findRenderObject() as RenderParagraph;
        final before = paragraph.size;
        await tester.pumpWidget(app(ranges, 20));
        await tester.pumpAndSettle();
        expect(textKey.currentContext!.findRenderObject(), same(paragraph));
        expect(paragraph.size, before);
        expect((paragraph.text as TextSpan).children, isNull);
        final painter = tester
            .widgetList<CustomPaint>(find.byType(CustomPaint))
            .map((w) => w.painter)
            .whereType<SourceHighlightPainter>()
            .single;
        expect(painter.paintedRectangles, greaterThanOrEqualTo(500));
        await tester.pumpWidget(app(ranges, 28));
        await tester.pumpAndSettle();
        expect(paragraph.size.height, greaterThan(before.height));
        expect(
          tester
              .widgetList<CustomPaint>(find.byType(CustomPaint))
              .map((w) => w.painter)
              .whereType<SourceHighlightPainter>()
              .single
              .paintedRectangles,
          greaterThanOrEqualTo(500),
        );
        await tester.pumpWidget(app(const [], 28));
        await tester.pumpAndSettle();
        expect(
          tester
              .widgetList<CustomPaint>(find.byType(CustomPaint))
              .map((w) => w.painter)
              .whereType<SourceHighlightPainter>()
              .single
              .paintedRectangles,
          0,
        );
        expect(tester.takeException(), isNull);
      },
    );
  }
}
