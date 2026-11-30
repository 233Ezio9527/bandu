import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';

import '../core/read_scope.dart';
import 'window_appearance.dart';

/// Saved colours share the already laid-out paragraph. They must not fragment
/// one paragraph into thousands of native font/style runs. Coordinates include
/// generated indentation only at the final paint boundary, never in storage.
class SourceHighlights extends StatelessWidget {
  const SourceHighlights({
    super.key,
    required this.textKey,
    required this.sourceStart,
    required this.prefixLength,
    required this.ranges,
    this.fillColor,
    this.lineColor,
    required this.child,
  });
  final GlobalKey textKey;
  final Color? fillColor, lineColor;
  final int sourceStart, prefixLength;
  final List<SourceRange> ranges;
  final Widget child;

  @override
  Widget build(BuildContext context) => CustomPaint(
    painter: SourceHighlightPainter(
      textKey: textKey,
      sourceStart: sourceStart,
      prefixLength: prefixLength,
      ranges: ranges,
      fillColor: WindowAppearance.of(context)
          .background(fillColor ?? const Color(0xffffe6a1)),
      lineColor: WindowAppearance.of(context)
          .foreground(lineColor ?? const Color(0xffb4811b)),
    ),
    child: child,
  );
}

class SourceHighlightPainter extends CustomPainter {
  SourceHighlightPainter({
    required this.textKey,
    required this.sourceStart,
    required this.prefixLength,
    required this.ranges,
    Color fillColor = const Color(0xffffe6a1),
    Color lineColor = const Color(0xffb4811b),
  }) : _fill = (Paint()..color = fillColor),
       _line = (Paint()
         ..color = lineColor
         ..strokeWidth = 1);
  final GlobalKey textKey;
  final int sourceStart, prefixLength;
  final List<SourceRange> ranges;
  int paintedRectangles = 0;
  final Paint _fill, _line;

  @override
  void paint(Canvas canvas, Size size) {
    paintedRectangles = 0;
    if (ranges.isEmpty) return;
    final paragraph = textKey.currentContext?.findRenderObject();
    if (paragraph is! RenderParagraph || !paragraph.hasSize) return;
    final length = paragraph.text.toPlainText().length;
    canvas.save();
    canvas.clipRect(Offset.zero & size);
    for (final range in ranges) {
      final from = (range.start - sourceStart + prefixLength).clamp(0, length);
      final to = (range.end - sourceStart + prefixLength).clamp(from, length);
      if (to <= from) continue;
      final boxes = paragraph.getBoxesForSelection(
        TextSelection(baseOffset: from, extentOffset: to),
      );
      for (final box in boxes) {
        final rect = box.toRect();
        // Masked characters can have zero advance. Do not paint filtered text
        // or invent a visible line for its canonical-but-hidden source range.
        if (rect.width <= 0 || rect.height <= 0) continue;
        canvas.drawRect(rect, _fill);
        canvas.drawLine(
          Offset(rect.left, rect.bottom - .5),
          Offset(rect.right, rect.bottom - .5),
          _line,
        );
        paintedRectangles++;
      }
    }
    canvas.restore();
  }

  // The child's font, text scaler, alignment and width can change even when
  // source ranges remain identical. Read its current geometry on each repaint.
  @override
  bool shouldRepaint(SourceHighlightPainter oldDelegate) => true;
}
