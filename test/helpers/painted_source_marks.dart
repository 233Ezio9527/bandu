import 'package:bandu_reader/ui/source_highlights.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

class PaintedSourceMark {
  const PaintedSourceMark(this.text, this.style);
  final String text;
  final TextStyle? style;
}

/// Inspect marks only after their real painter has drawn nonempty glyph boxes.
/// Native screenshots are independently checked for the actual amber pixels.
List<PaintedSourceMark> paintedSourceMarks(WidgetTester tester) {
  final result = <PaintedSourceMark>[];
  for (final widget in tester.widgetList<SourceHighlights>(
    find.byType(SourceHighlights),
  )) {
    final painter =
        tester
                .widget<CustomPaint>(
                  find.descendant(
                    of: find.byWidget(widget),
                    matching: find.byType(CustomPaint),
                  ),
                )
                .painter!
            as SourceHighlightPainter;
    if (painter.paintedRectangles == 0) continue;
    final span = (widget.child as RichText).text as TextSpan;
    final text = span.toPlainText();
    for (final range in widget.ranges) {
      final a = range.start - widget.sourceStart + widget.prefixLength;
      final z = range.end - widget.sourceStart + widget.prefixLength;
      result.add(PaintedSourceMark(text.substring(a, z), span.style));
    }
  }
  return result;
}
