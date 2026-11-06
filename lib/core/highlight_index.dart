import 'read_scope.dart';

/// Source coordinates only. The caller supplies a bounded reading window;
/// paragraph painting starts with a binary search rather than scanning every
/// saved mark for every paragraph. Generated indentation has no source range.
class SourceHighlightIndex {
  SourceHighlightIndex(Iterable<SourceRange> ranges)
    : _ranges = List.unmodifiable(mergeRanges(ranges));

  final List<SourceRange> _ranges;

  Iterable<SourceRange> overlapping(int start, int end) sync* {
    if (end <= start) return;
    var low = 0, high = _ranges.length;
    while (low < high) {
      final mid = (low + high) ~/ 2;
      if (_ranges[mid].end <= start) {
        low = mid + 1;
      } else {
        high = mid;
      }
    }
    for (var i = low; i < _ranges.length && _ranges[i].start < end; i++) {
      final range = _ranges[i];
      yield SourceRange(
        range.start < start ? start : range.start,
        range.end > end ? end : range.end,
      );
    }
  }
}
