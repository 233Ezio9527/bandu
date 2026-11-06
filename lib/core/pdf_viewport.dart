import 'dart:math' as math;
import 'dart:ui';

import '../data/pdf_options.dart';

class PdfViewportPlacement {
  const PdfViewportPlacement(this.offset, this.zoom);
  final Offset offset;
  final double zoom;
}

/// A null zoom follows fit; a custom ratio keeps the original page pan.
PdfViewportPlacement placePdfViewport({
  required Rect page,
  required Size viewport,
  required PdfPosition position,
  required String fit,
  required bool singlePage,
}) {
  if (!page.isFinite ||
      page.width <= 0 ||
      page.height <= 0 ||
      !viewport.isFinite ||
      viewport.width <= 16 ||
      viewport.height <= 16 ||
      !position.validFor(position.page + 1) ||
      !['width', 'page'].contains(fit)) {
    throw ArgumentError('PDF 视口尺寸或适应方式无效');
  }
  final width = (viewport.width - 16) / page.width;
  final height = (viewport.height - 16) / page.height;
  final custom = position.zoomRatio;
  final zoom = custom != null
      ? custom * viewport.width / page.width
      : fit == 'page'
      ? math.min(width, height)
      : width;
  final Offset offset;
  if (custom != null) {
    offset = Offset(
      page.left + page.width * position.xFraction,
      page.top + page.height * position.fraction,
    );
  } else if (singlePage && fit == 'page') {
    offset = Offset(
      page.center.dx - viewport.width / zoom / 2,
      page.center.dy - viewport.height / zoom / 2,
    );
  } else {
    offset = Offset(
      page.center.dx - viewport.width / zoom / 2,
      position.fraction == 0
          ? page.top - 8 / zoom
          : page.top + page.height * position.fraction,
    );
  }
  return PdfViewportPlacement(offset, zoom);
}
