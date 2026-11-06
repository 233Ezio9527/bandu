import 'package:characters/characters.dart';

import 'epub_presentation.dart';
import 'epub_navigation.dart';
import 'read_scope.dart';
import 'text_filter_policy.dart';
import 'markdown_resources.dart';
import 'markdown_presentation.dart';

const defaultReadingWindowBlocks = 2;

/// Canonical offsets are UTF-16, matching Dart and Flutter's TextSelection.
class TextBlock {
  const TextBlock(this.ordinal, this.start, this.text);
  final int ordinal;
  final int start;
  final String text;
  int get end => start + text.length;
}

/// Incremental, paragraph-aware chunking. A book with no newlines stays bounded.
/// Display chunks never add characters to the canonical source.
class BlockAssembler {
  BlockAssembler({this.targetUnits = 4096}) {
    if (targetUnits < 8) throw ArgumentError.value(targetUnits);
  }
  final int targetUnits;
  String _pending = '';
  int _ordinal = 0;
  int _offset = 0;
  int peakPendingUnits = 0;

  Iterable<TextBlock> add(String input) sync* {
    // Bound each concatenation even if a caller provides a very large string.
    for (var i = 0; i < input.length; i += targetUnits) {
      final end = (i + targetUnits).clamp(0, input.length);
      _pending += input.substring(i, end);
      if (_pending.length > peakPendingUnits) {
        peakPendingUnits = _pending.length;
      }
      // Keep a small suffix so a grapheme crossing an input chunk is not split.
      while (_pending.length > targetUnits * 2) {
        var boundary = _pending.lastIndexOf('\n', targetUnits - 1) + 1;
        boundary = boundary == 0
            ? _graphemeBoundary(_pending, targetUnits)
            : boundary;
        yield _take(boundary);
      }
    }
  }

  Iterable<TextBlock> finish() sync* {
    while (_pending.length > targetUnits) {
      var boundary = _pending.lastIndexOf('\n', targetUnits - 1) + 1;
      boundary = boundary == 0
          ? _graphemeBoundary(_pending, targetUnits)
          : boundary;
      yield _take(boundary);
    }
    if (_pending.isNotEmpty) yield _take(_pending.length);
  }

  TextBlock _take(int length) {
    final result = TextBlock(
      _ordinal++,
      _offset,
      _pending.substring(0, length),
    );
    _pending = _pending.substring(length);
    _offset += length;
    return result;
  }

  int _graphemeBoundary(String text, int maximum) {
    var length = 0;
    for (final grapheme in text.characters) {
      if (length + grapheme.length > maximum) break;
      length += grapheme.length;
    }
    // A pathological, extremely long grapheme must not loop indefinitely.
    if (length == 0) {
      throw const FormatException('单个组合字符过长，无法安全分块');
    }
    return length;
  }
}

class ReadingWindow {
  const ReadingWindow(
    this.bookId,
    this.blocks, {
    this.presentation = const [],
    this.epubPath,
    this.startsParagraph = true,
    this.endsParagraph = true,
    this.hidden = const [],
    this.links = const [],
    this.markupHidden = const [],
    this.markdownResources,
    this.markdownBlocks = const [],
  });
  final int bookId;
  final List<TextBlock> blocks;
  final List<EpubRun> presentation;
  final List<EpubLinkSpan> links;
  final String? epubPath;
  final bool startsParagraph, endsParagraph;
  final List<SourceRange> hidden;
  final List<SourceRange> markupHidden;
  final MarkdownAssetAccess? markdownResources;
  final List<MarkdownBlock> markdownBlocks;
  String get text => blocks.map((b) => b.text).join();
  List<SourceRange> get displayHidden =>
      mergeRanges([...hidden, ...markupHidden]);
  String get maskedText => maskHidden(text, start, displayHidden);
  int get start => blocks.isEmpty ? 0 : blocks.first.start;
  int get firstOrdinal => blocks.isEmpty ? 0 : blocks.first.ordinal;
  int get nextOrdinal => blocks.isEmpty ? 0 : blocks.last.ordinal + 1;

  SourceSelection select(int baseOffset, int extentOffset) {
    final content = text;
    final from = baseOffset < extentOffset ? baseOffset : extentOffset;
    final to = baseOffset < extentOffset ? extentOffset : baseOffset;
    if (from < 0 || to > content.length) {
      throw RangeError('选区超出当前原文窗口');
    }
    return SourceSelection(
      bookId,
      start + from,
      start + to,
      content.substring(from, to),
      hidden: hidden,
    );
  }
}

class SourceSelection {
  const SourceSelection(
    this.bookId,
    this.start,
    this.end,
    this.text, {
    this.hidden = const [],
  });
  final int bookId;
  final int start;
  final int end;
  final String text;
  final List<SourceRange> hidden;
  String get displayText => removeHidden(text, start, hidden);
}
