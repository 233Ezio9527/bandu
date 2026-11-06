import 'pdf_text.dart';
import 'read_scope.dart';

/// A presentation page number never becomes a source coordinate. A true single
/// page view contains one native page proxy while the source keeps its order.
class PdfViewMapping {
  PdfViewMapping(this.sourceCount, {this.singlePage}) {
    if (sourceCount < 1 ||
        singlePage != null && (singlePage! < 0 || singlePage! >= sourceCount)) {
      throw ArgumentError('PDF 显示页映射无效');
    }
  }
  final int sourceCount;
  final int? singlePage;
  int get viewCount => singlePage == null ? sourceCount : 1;
  int sourceIndex(int viewIndex) {
    if (viewIndex < 0 || viewIndex >= viewCount) {
      throw RangeError.range(viewIndex, 0, viewCount - 1);
    }
    return singlePage ?? viewIndex;
  }

  int? viewIndex(int sourceIndex) {
    if (sourceIndex < 0 || sourceIndex >= sourceCount) {
      throw RangeError.range(sourceIndex, 0, sourceCount - 1);
    }
    return singlePage == null
        ? sourceIndex
        : singlePage == sourceIndex
        ? 0
        : null;
  }
}

/// Preflight actual endpoints before loading intermediate native text pages.
/// Using whole edge-page sizes incorrectly rejects a short selection on a
/// dense page, even though its actual selected text is small.
SourceRange pdfSelectionEnvelope(
  PdfIndexedPage first,
  PdfIndexedPage last,
  int firstIndex,
  int lastIndexInclusive,
) {
  if (last.ordinal < first.ordinal ||
      last.ordinal - first.ordinal > 127 ||
      firstIndex < 0 ||
      firstIndex >= first.end - first.start ||
      lastIndexInclusive < 0 ||
      lastIndexInclusive >= last.end - last.start) {
    throw ArgumentError('PDF 选文端点或跨页范围无效');
  }
  final from = first.start + firstIndex,
      to = last.start + lastIndexInclusive + 1;
  if (to <= from || to - from > 32768) {
    throw RangeError('选文较长，请缩短至 32768 个 UTF-16 单元以内');
  }
  return SourceRange(from, to);
}
