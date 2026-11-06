import 'dart:async';

class SourceRange {
  const SourceRange(this.start, this.end);
  final int start, end;
  @override
  bool operator ==(Object other) =>
      other is SourceRange && start == other.start && end == other.end;
  @override
  int get hashCode => Object.hash(start, end);
}

List<SourceRange> mergeRanges(Iterable<SourceRange> values) {
  final sorted = values.where((v) => v.start >= 0 && v.end > v.start).toList()
    ..sort((a, b) => a.start.compareTo(b.start));
  final result = <SourceRange>[];
  for (final value in sorted) {
    if (result.isNotEmpty && value.start <= result.last.end) {
      final last = result.removeLast();
      result.add(
        SourceRange(last.start, value.end > last.end ? value.end : last.end),
      );
    } else {
      result.add(value);
    }
  }
  return result;
}

bool coversRange(Iterable<SourceRange> allowed, SourceRange source) =>
    source.end > source.start &&
    mergeRanges(allowed)
        .any((v) => v.start <= source.start && v.end >= source.end);

/// Reset on geometry/navigation changes, never on unrelated streamed AI text.
class StableReadTracker {
  StableReadTracker(this.onRead, {this.delay = const Duration(seconds: 2)});
  final void Function(List<SourceRange>) onRead;
  final Duration delay;
  Timer? _timer;
  List<SourceRange> _last = const [];
  bool _active = true;
  void update(List<SourceRange> ranges, {bool active = true}) {
    final next = mergeRanges(ranges);
    final same =
        next.length == _last.length &&
        List.generate(next.length, (i) => next[i] == _last[i]).every((v) => v);
    if (_active == active && same) return;
    _timer?.cancel();
    _last = next;
    _active = active;
    if (active && next.isNotEmpty) _timer = Timer(delay, () => onRead(next));
  }

  void dispose() => _timer?.cancel();
}

List<SourceRange> subtractRanges(
  List<SourceRange> allowed,
  List<SourceRange> hidden,
) {
  final result = <SourceRange>[];
  final exclusions = mergeRanges(hidden);
  for (final range in mergeRanges(allowed)) {
    var a = range.start;
    for (final h in exclusions) {
      if (h.end <= a) continue;
      if (h.start >= range.end) break;
      if (h.start > a) result.add(SourceRange(a, h.start));
      a = (a > h.end ? a : h.end);
      if (a >= range.end) break;
    }
    if (a < range.end) result.add(SourceRange(a, range.end));
  }
  return result;
}
