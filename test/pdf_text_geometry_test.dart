import 'dart:ui';

import 'package:bandu_reader/core/pdf_text_geometry.dart';
import 'package:bandu_reader/core/read_scope.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('partial viewport never grants lower lines or a clipped glyph', () {
    final result = visiblePdfTextRanges(
      text: 'AB\nCD',
      start: 100,
      boxes: [
        const Rect.fromLTWH(0, 0, 10, 10),
        const Rect.fromLTWH(10, 0, 10, 10),
        Rect.zero,
        const Rect.fromLTWH(0, 100, 10, 10),
        const Rect.fromLTWH(10, 100, 10, 10),
      ],
      viewport: const Rect.fromLTWH(0, 0, 20, 20),
    );
    expect(result, [const SourceRange(100, 102)]);
    expect(
      visiblePdfTextRanges(
        text: 'A',
        start: 0,
        boxes: [const Rect.fromLTWH(0, 0, 10, 10)],
        viewport: const Rect.fromLTWH(5, 0, 20, 20),
      ),
      isEmpty,
    );
  });
  test('surrogate pairs are atomic and an occluding toolbar excludes their whole glyph', () {
    final boxes = [
      const Rect.fromLTWH(0, 0, 10, 10),
      const Rect.fromLTWH(10, 0, 10, 10),
      const Rect.fromLTWH(10, 0, 10, 10),
      const Rect.fromLTWH(20, 0, 10, 10),
    ];
    final result = visiblePdfTextRanges(
      text: 'A💡B',
      start: 0,
      boxes: boxes,
      viewport: const Rect.fromLTWH(0, 0, 20, 20),
    );
    expect(result, [const SourceRange(0, 3)]);
    final occluded = visiblePdfTextRanges(
      text: 'A💡B',
      start: 0,
      boxes: boxes,
      viewport: const Rect.fromLTWH(0, 0, 40, 20),
      occlusions: [const Rect.fromLTWH(15, 0, 2, 10)],
    );
    expect(occluded, [const SourceRange(0, 1), const SourceRange(3, 5)]);
  });
  test('only whitespace between visible glyphs bridges gaps, including the canonical final newline', () {
    final result = visiblePdfTextRanges(
      text: 'A \nB',
      start: 137,
      boxes: [
        const Rect.fromLTWH(0, 0, 10, 10),
        Rect.zero,
        Rect.zero,
        const Rect.fromLTWH(0, 20, 10, 10),
      ],
      viewport: const Rect.fromLTWH(0, 0, 100, 100),
    );
    expect(result, [const SourceRange(137, 142)]);
  });
  test('selection alignment expands a combining emoji rather than cutting its UTF-16 units', () {
    const text = 'A👩🏽‍🚀Z';
    expect(alignPdfTextSelection(text, 2, 5), SourceRange(1, text.length - 1));
    expect(() => alignPdfTextSelection(text, -1, 3), throwsArgumentError);
    expect(
      () => visiblePdfTextRanges(
        text: text,
        start: 0,
        boxes: [],
        viewport: const Rect.fromLTWH(0, 0, 100, 100),
      ),
      throwsFormatException,
    );
  });
}
