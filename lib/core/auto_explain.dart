import 'dart:async';

import 'read_scope.dart';

/// A bounded, cancelable dwell timer. No text, networking or whole-book cache.
class AutoExplainTracker {
  AutoExplainTracker(this.onExplain);
  final void Function(SourceRange) onExplain;
  Timer? _timer;
  SourceRange? _current;
  SourceRange? _attempted;
  List<SourceRange> _consumed = const [];
  bool _active = false, _disposed = false;
  Duration _delay = const Duration(seconds: 10);
  int _threshold = 100;

  void reset() {
    _timer?.cancel();
    _current = null;
    _attempted = null;
    _consumed = const [];
    _active = false;
  }

  /// An explicit resume retries an unfinished attempt without forgetting
  /// successfully explained source ranges. Book changes use [reset] instead.
  void resume() {
    _timer?.cancel();
    _current = null;
    _attempted = null;
    _active = false;
  }

  void finishAttempt(SourceRange range) {
    if (_attempted == range) _attempted = null;
  }

  void noteExplained(SourceRange range) {
    _timer?.cancel();
    _attempted = null;
    _consumed = mergeRanges([..._consumed, range]);
    if (_consumed.length > 128) {
      // The repository checks persisted successful history before dispatch;
      // this bounded nearby cache only avoids unnecessary dwell work.
      _consumed.sort(
        (a, b) => (a.start - range.start).abs().compareTo(
          (b.start - range.start).abs(),
        ),
      );
      _consumed = mergeRanges(_consumed.take(128));
    }
    // Completion may belong to the old viewport. Re-evaluate the latest one
    // so finishing that old answer does not cancel its fresh dwell forever.
    final current = _current;
    if (current != null) {
      _current = null;
      update([current], active: _active, delay: _delay, threshold: _threshold);
    }
  }

  void update(
    List<SourceRange> ranges, {
    required bool active,
    required Duration delay,
    required int threshold,
  }) {
    if (_disposed) return;
    final current = ranges.isEmpty ? null : ranges.first;
    if (_current == current &&
        _active == active &&
        _delay == delay &&
        _threshold == threshold) {
      return;
    }
    _timer?.cancel();
    _current = current;
    _active = active;
    _delay = delay;
    _threshold = threshold;
    if (!active || current == null || current.end <= current.start) return;
    if (_attempted == current) return;
    var novel = current.end - current.start;
    for (final old in _consumed) {
      final a = old.start > current.start ? old.start : current.start;
      final b = old.end < current.end ? old.end : current.end;
      if (b > a) novel -= b - a;
    }
    if (novel <= 0 || novel * 100 < (current.end - current.start) * threshold) {
      return;
    }
    _timer = Timer(delay, () {
      if (_disposed || !_active || _current != current) return;
      // Reserving an attempt prevents a duplicate while its asynchronous
      // permission/history checks run. Only successful output is consumed.
      _attempted = current;
      onExplain(current);
    });
  }

  void dispose() {
    _disposed = true;
    _timer?.cancel();
  }
}
