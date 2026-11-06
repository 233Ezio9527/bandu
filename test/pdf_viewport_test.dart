import 'dart:ui';

import 'package:bandu_reader/core/pdf_viewport.dart';
import 'package:bandu_reader/data/pdf_options.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const page = Rect.fromLTWH(20, 1000, 600, 800);
  test('fitted single pages stay fully visible and centered in phone/tablet orientations', () {
    for (final size in [
      const Size(393, 640),
      const Size(852, 260),
      const Size(800, 1100),
      const Size(1280, 630),
    ]) {
      final placed = placePdfViewport(
        page: page,
        viewport: size,
        position: const PdfPosition(8),
        fit: 'page',
        singlePage: true,
      );
      expect(
        page.width * placed.zoom,
        lessThanOrEqualTo(size.width - 16 + .0001),
      );
      expect(
        page.height * placed.zoom,
        lessThanOrEqualTo(size.height - 16 + .0001),
      );
      expect(
        placed.offset.dx + size.width / placed.zoom / 2,
        closeTo(page.center.dx, .0001),
      );
      expect(
        placed.offset.dy + size.height / placed.zoom / 2,
        closeTo(page.center.dy, .0001),
      );
    }
  });
  test('fit width follows viewport size while retaining the source page vertical fraction', () {
    for (final size in [const Size(393, 640), const Size(852, 260)]) {
      final placed = placePdfViewport(
        page: page,
        viewport: size,
        position: const PdfPosition(8, fraction: .37),
        fit: 'width',
        singlePage: false,
      );
      expect(page.width * placed.zoom, closeTo(size.width - 16, .0001));
      expect(placed.offset.dy, closeTo(page.top + page.height * .37, .0001));
    }
  });
  test('custom pan and relative zoom remain independent of fit selection and viewport width', () {
    for (final size in [const Size(393, 640), const Size(852, 260)]) {
      final placed = placePdfViewport(
        page: page,
        viewport: size,
        position: const PdfPosition(
          8,
          fraction: .35,
          xFraction: .2,
          zoomRatio: 1.8,
        ),
        fit: 'page',
        singlePage: true,
      );
      expect(placed.zoom * page.width / size.width, closeTo(1.8, .0001));
      expect(placed.offset, const Offset(140, 1280));
    }
  });
  test('zero layout and malformed persisted coordinates do not produce nonfinite transforms', () {
    expect(
      () => placePdfViewport(
        page: page,
        viewport: Size.zero,
        position: const PdfPosition(0),
        fit: 'page',
        singlePage: true,
      ),
      throwsArgumentError,
    );
    expect(
      () => placePdfViewport(
        page: page,
        viewport: const Size(393, 640),
        position: const PdfPosition(0, zoomRatio: double.nan),
        fit: 'page',
        singlePage: true,
      ),
      throwsArgumentError,
    );
  });
}
