import 'dart:ui';

import 'package:characters/characters.dart';

import 'read_scope.dart';
import 'pdf_text.dart';

/// Boxes have already been transformed into document coordinates by the PDF
/// adapter. Only fully visible graphemes may become evidence or actual reads.
List<SourceRange> visiblePdfTextRanges({
  required String text,
  required int start,
  required List<Rect> boxes,
  required Rect viewport,
  List<Rect> occlusions = const [],
}) {
  if (text.length != boxes.length ||
      text.length > maxPdfTextPageUnits ||
      start < 0) {
    throw const FormatException('PDF 字符与位置数量不一致');
  }
  if (text.isEmpty || viewport.isEmpty || !viewport.isFinite) return const [];
  final visible = <SourceRange>[];
  var offset = 0;
  for (final cluster in text.characters) {
    Rect? ink;
    for (var i = offset; i < offset + cluster.length; i++) {
      final box = boxes[i];
      if (!box.isFinite || box.isEmpty) continue;
      ink = ink == null ? box : ink.expandToInclude(box);
    }
    if (ink != null &&
        ink.left >= viewport.left &&
        ink.right <= viewport.right &&
        ink.top >= viewport.top &&
        ink.bottom <= viewport.bottom &&
        !occlusions.any((r) => r.overlaps(ink!))) {
      visible.add(SourceRange(offset, offset + cluster.length));
    }
    offset += cluster.length;
  }
  if (visible.isEmpty) return const [];
  final joined = <SourceRange>[];
  for (final range in mergeRanges(visible)) {
    if (joined.isNotEmpty &&
        text.substring(joined.last.end, range.start).trim().isEmpty) {
      final previous = joined.removeLast();
      joined.add(SourceRange(previous.start, range.end));
    } else {
      joined.add(range);
    }
  }
  final first = joined.first;
  if (text.substring(0, first.start).trim().isEmpty) {
    joined[0] = SourceRange(0, first.end);
  }
  final last = joined.last;
  // The canonical page ending is associated with its final visible glyph.
  if (text.substring(last.end).trim().isEmpty) {
    joined[joined.length - 1] = SourceRange(last.start, text.length + 1);
  }
  return [for (final r in joined) SourceRange(start + r.start, start + r.end)];
}

SourceRange alignPdfTextSelection(String text, int from, int to) {
  if (from < 0 ||
      to <= from ||
      to > text.length ||
      text.length > maxPdfTextPageUnits) {
    throw ArgumentError('PDF 选文范围无效');
  }
  var position = 0, a = from, z = to;
  for (final cluster in text.characters) {
    final end = position + cluster.length;
    if (position < from && from < end) a = position;
    if (position < to && to < end) {
      z = end;
      break;
    }
    position = end;
  }
  return SourceRange(a, z);
}
