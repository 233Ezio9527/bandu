import 'package:characters/characters.dart';

/// Keeps a bounded suffix, prefers paragraph
/// ends near the requested length, and never inserts characters into source.
class AutomaticChapterSegments {
  AutomaticChapterSegments({
    this.targetUnits = 3000,
    this.maxSegments = 20000,
  }) {
    if (targetUnits < 1000 || targetUnits > 50000 || maxSegments < 1) {
      throw ArgumentError('自动分段长度应为 1000–50000 个原文单元');
    }
  }
  final int targetUnits, maxSegments;
  final List<int> _starts = [0];
  String _pending = '';
  int _consumed = 0, _received = 0;
  bool _finished = false;
  int peakPendingUnits = 0;
  bool get exceedsLimit => _starts.length > maxSegments;
  List<int> get starts => List.unmodifiable(_starts);

  void add(int sourceStart, String text) {
    if (_finished || sourceStart != _received) {
      throw StateError('自动分段原文不连续');
    }
    _received += text.length;
    if (exceedsLimit) return;
    for (var i = 0; i < text.length; i += targetUnits) {
      _pending += text.substring(i, (i + targetUnits).clamp(0, text.length));
      if (_pending.length > peakPendingUnits) {
        peakPendingUnits = _pending.length;
      }
      while (_pending.length > targetUnits * 2) {
        _take();
        if (exceedsLimit) {
          _pending = '';
          return;
        }
      }
    }
  }

  void finish() {
    if (_finished) return;
    _finished = true;
    if (exceedsLimit) return;
    while (_pending.length > targetUnits) {
      _take();
      if (exceedsLimit) {
        _pending = '';
        return;
      }
    }
    // The final suffix belongs to the last start; an empty file has no section.
    _pending = '';
    if (_received == 0) _starts.clear();
  }

  void _take() {
    var boundary = _pending.lastIndexOf('\n', targetUnits - 1) + 1;
    if (boundary < targetUnits ~/ 2) {
      boundary = 0;
      for (final grapheme in _pending.characters) {
        if (boundary + grapheme.length > targetUnits) break;
        boundary += grapheme.length;
      }
      if (boundary == 0) throw const FormatException('单个组合字符过长，无法安全分段');
    }
    _pending = _pending.substring(boundary);
    _consumed += boundary;
    _starts.add(_consumed);
  }
}
