import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/gestures.dart';

import 'copy_text.dart';
import 'source_highlights.dart';
import 'markdown_image.dart';
import 'reading_canvas.dart';
import 'window_appearance.dart';

import 'package:path/path.dart' as p;

import '../core/epub_presentation.dart';
import '../core/epub_visual_position.dart';
import '../core/epub_navigation.dart';
import '../core/epub_source.dart';
import '../core/text_blocks.dart';
import '../core/read_scope.dart';
import '../core/highlight_index.dart';
import '../core/text_filter_policy.dart';
import '../core/markdown_presentation.dart';
import 'markdown_source_table.dart';
import '../data/reading_options.dart';

/// Finish pending cache writes before permanently deleting an EPUB's files.
Future<void> waitForEpubImages() =>
    _EpubImageState._queue ?? Future<void>.value();

/// Each selectable contributes a known display range. Removed image markers,
/// paragraph separators, and generated indents are mapped back to canonical
/// UTF-16 positions, including reverse selections and repeated text.
class EpubPiece {
  EpubPiece(
    this.start,
    this.end, {
    this.image,
    this.visual,
    this.prefix = '',
    this.markdown,
    this.tableCell = false,
    this.tableHeader = false,
    this.align,
    GlobalKey? key,
  }) : key = key ?? GlobalKey();
  final int start, end;
  final String? image;
  final EpubVisualPosition? visual;
  final String prefix;
  final MarkdownBlock? markdown;
  final bool tableCell, tableHeader;
  final String? align;
  final GlobalKey key;
  int displayStart = 0;
}

class _MarkdownTableGroup {
  _MarkdownTableGroup(this.rows, this.columns, this.pieces);
  final List<MarkdownBlock> rows;
  final int columns;
  final Map<(int, int), List<EpubPiece>> pieces;
}

class EpubSurface extends StatefulWidget {
  const EpubSurface({
    super.key,
    required this.window,
    required this.fontSize,
    required this.onSelection,
    this.highlight,
    this.savedHighlights = const [],
    this.initialOffset,
    this.onPosition,
    this.embedded = false,
    this.onPartialSelection,
    this.onSelectionRejected,
    this.options = const ReadingOptions(),
    this.onLink,
  });
  final ReadingWindow window;
  final ValueChanged<EpubLinkSpan>? onLink;
  final double fontSize;
  final ReadingOptions options;
  final ValueChanged<SourceSelection> onSelection;
  final SourceSelection? highlight;
  final List<SourceRange> savedHighlights;
  final int? initialOffset;
  final ValueChanged<int>? onPosition;
  final bool embedded;
  final ValueChanged<SourceSelection?>? onPartialSelection;
  final ValueChanged<String>? onSelectionRejected;
  @override
  EpubSurfaceState createState() => EpubSurfaceState();
}

class SourceAnchor {
  const SourceAnchor(this.offset, this.globalY, {this.visual});
  final int offset;
  final double globalY;
  final EpubVisualPosition? visual;
}

/// Display geometry for a page break; canonical identity remains [anchor].
class EpubPageBoundary {
  const EpubPageBoundary(this.anchor, this.advance, this.visibleBottom);
  final SourceAnchor anchor;
  final double advance, visibleBottom;
}

class EpubSurfaceState extends State<EpubSurface> {
  final _scroll = ScrollController();
  final _viewport = GlobalKey();
  final _selectionKey = GlobalKey<SelectionAreaState>();
  final _notifier = SelectionListenerNotifier();
  late List<EpubPiece> _pieces;
  List<Object> _nodes = const [];
  List<SourceRange> _structureHidden = const [];
  late String _canonical, _masked;
  late int _trimmedLength;
  late SourceHighlightIndex _highlightIndex;
  late SourceHighlightIndex _savedHighlightIndex;
  late EpubLinkIndex _linkIndex;
  final _recognizers = <int, TapGestureRecognizer>{};
  SourceSelection? _chosen;
  int? _visible;
  bool _restoring = true;
  bool _tableSelectionRejected = false;

  static const tableSelectionWarning = '选区跨越未显示的表格单元格，请切换行列或缩短选区';

  @override
  void initState() {
    super.initState();
    _notifier.addListener(_selected);
    _scroll.addListener(_position);
    _compose();
    _composeHighlights();
    _reveal();
  }

  EpubStyle _style(int offset) {
    for (final r in widget.window.presentation) {
      if (r.image == null && r.start <= offset && r.end > offset) {
        return r.style;
      }
    }
    return const EpubStyle();
  }

  void _composeHighlights() {
    final active = widget.highlight;
    _highlightIndex = SourceHighlightIndex([
      if (active != null && active.bookId == widget.window.bookId)
        SourceRange(active.start, active.end),
    ]);
    _savedHighlightIndex = SourceHighlightIndex(widget.savedHighlights);
  }

  void _compose({bool preserveKeys = false}) {
    for (final r in _recognizers.values) {
      r.dispose();
    }
    _recognizers.clear();
    _linkIndex = EpubLinkIndex(widget.window.links);
    final keys = preserveKeys
        ? {
            for (final piece in _pieces)
              (
                piece.start,
                piece.end,
                piece.image,
                piece.visual?.document,
                piece.visual?.occurrence,
              ): piece.key,
          }
        : <(int, int, String?, String?, int?), GlobalKey>{};
    final w = widget.window;
    final text = w.text;
    _canonical = text;
    _masked = w.maskedText;
    _trimmedLength = text.trimRight().length;
    _pieces = [];
    _nodes = _pieces;
    _structureHidden = const [];
    if (w.markdownBlocks.isNotEmpty) {
      _composeMarkdown(keys);
      return;
    }
    void paragraphs(int start, int end) {
      var cursor = start;
      void add(int to) {
        if (to > cursor &&
            removeHidden(
              text.substring(cursor, to),
              w.start + cursor,
              w.displayHidden,
            ).trim().isNotEmpty) {
          final style = _style(w.start + cursor);
          final indent =
              (cursor == 0 && !w.startsParagraph) ||
                  style.align == 'center' ||
                  style.align == 'right'
              ? 0
              : widget.options.firstLineIndent >= 0
              ? widget.options.firstLineIndent
              : (style.indent / style.scale).round().clamp(0, 8);
          _pieces.add(
            EpubPiece(
              w.start + cursor,
              w.start + to,
              prefix: '\u2003' * indent,
              key: keys[(w.start + cursor, w.start + to, null, null, null)],
            ),
          );
        }
      }

      for (final match in RegExp(
        r'\n{2,}',
      ).allMatches(text.substring(start, end))) {
        add(start + match.start);
        cursor = start + match.end;
      }
      add(end);
    }

    var cursor = 0;
    final occurrences = <(int, String, String), int>{};
    for (final r in w.presentation.where((r) => r.image != null)) {
      final start = (r.start - w.start).clamp(0, text.length);
      final end = (r.end - w.start).clamp(start, text.length);
      if (start < cursor || r.end < w.start) continue;
      paragraphs(cursor, start);
      if (end > start &&
          removeHidden(
            text.substring(start, end),
            w.start + start,
            w.hidden,
          ).trim().isEmpty) {
        cursor = end;
        continue;
      }
      final identity = (w.start + start, r.document ?? '', r.image!);
      final occurrence = occurrences[identity] ?? 0;
      occurrences[identity] = occurrence + 1;
      final visual = EpubVisualPosition(
        offset: w.start + start,
        document: r.document ?? '',
        resource: r.image!,
        occurrence: occurrence,
      );
      _pieces.add(
        EpubPiece(
          w.start + start,
          w.start + end,
          image: r.image,
          visual: visual,
          key:
              keys[(
                w.start + start,
                w.start + end,
                r.image,
                visual.document,
                visual.occurrence,
              )],
        ),
      );
      cursor = end;
    }
    paragraphs(cursor, text.length);
    var display = 0;
    for (final piece in _pieces) {
      piece.displayStart = display;
      if (piece.image == null) {
        display += piece.prefix.length + piece.end - piece.start;
      }
    }
  }

  void _composeMarkdown(
    Map<(int, int, String?, String?, int?), GlobalKey> keys,
  ) {
    final w = widget.window, nodes = <Object>[], hidden = <SourceRange>[];
    final end = w.start + _canonical.length;
    final blocks =
        w.markdownBlocks
            .where((b) => b.start >= w.start && b.end <= end)
            .toList()
          ..sort((a, b) => a.start.compareTo(b.start));
    final tables = {
      for (final b in blocks)
        if (b.confirmed && b.tableId != null) b.tableId!,
    };
    final images = w.presentation.where((r) => r.image != null).toList();

    List<EpubPiece> pieces(
      int from,
      int to, {
      MarkdownBlock? block,
      bool cell = false,
      bool header = false,
      String? align,
    }) {
      final result = <EpubPiece>[];
      var cursor = from, first = true;
      void paragraph(int a, int b) {
        if (b <= a ||
            removeHidden(
              _canonical.substring(a - w.start, b - w.start),
              a,
              w.displayHidden,
            ).trim().isEmpty) {
          return;
        }
        final style = _style(a);
        final indent =
            cell ||
                block != null ||
                (a == w.start && !w.startsParagraph) ||
                style.align == 'center' ||
                style.align == 'right'
            ? 0
            : widget.options.firstLineIndent >= 0
            ? widget.options.firstLineIndent
            : (style.indent / style.scale).round().clamp(0, 8);
        final prefix = first && block?.kind == 'list'
            ? '${'\u2003' * block!.depth}${block.marker} '
            : '\u2003' * indent;
        first = false;
        result.add(
          EpubPiece(
            a,
            b,
            prefix: prefix,
            markdown: block,
            tableCell: cell,
            tableHeader: header,
            align: align,
            key: keys[(a, b, null, null, null)],
          ),
        );
      }

      void paragraphs(int a, int b) {
        var cursor = a;
        for (final match in RegExp(
          r'\n{2,}',
        ).allMatches(_canonical.substring(a - w.start, b - w.start))) {
          paragraph(cursor, a + match.start);
          cursor = a + match.end;
        }
        paragraph(cursor, b);
      }

      for (final image in images) {
        if (image.end <= from || image.start >= to) continue;
        final imageStart = image.start.clamp(from, to);
        final imageEnd = image.end.clamp(from, to);
        if (imageStart < cursor) continue;
        paragraphs(cursor, imageStart);
        if (removeHidden(
          _canonical.substring(imageStart - w.start, imageEnd - w.start),
          imageStart,
          w.hidden,
        ).trim().isNotEmpty) {
          final visual = EpubVisualPosition(
            offset: imageStart,
            document: '',
            resource: image.image!,
            occurrence: 0,
          );
          result.add(
            EpubPiece(
              imageStart,
              imageEnd,
              image: image.image,
              tableCell: cell,
              visual: visual,
              key: keys[(imageStart, imageEnd, image.image, '', 0)],
            ),
          );
        }
        cursor = imageEnd;
      }
      paragraphs(cursor, to);
      _pieces.addAll(result);
      return result;
    }

    var cursor = w.start;
    for (final block in blocks) {
      if (block.start < cursor) continue;
      if (block.tableId != null && tables.contains(block.tableId)) {
        final members = blocks
            .where((b) => b.tableId == block.tableId)
            .toList();
        final rows = members.where((b) => b.kind == 'tableRow').toList();
        if (rows.isEmpty) continue;
        nodes.addAll(pieces(cursor, block.start));
        final baseAlignments = members
            .where((b) => b.alignments.isNotEmpty)
            .first
            .alignments;
        final columns = rows.fold<int>(
          baseAlignments.length,
          (n, row) => math.max(n, row.cells.length),
        );
        final alignments = [
          for (var c = 0; c < columns; c++)
            c < baseAlignments.length ? baseAlignments[c] : 'left',
        ];
        final cells = <(int, int), List<EpubPiece>>{};
        for (final member in members) {
          if (member.kind == 'tableSeparator') {
            hidden.add(SourceRange(member.start, member.end));
            continue;
          }
          var previous = member.start;
          for (var column = 0; column < member.cells.length; column++) {
            final cell = member.cells[column];
            if (cell.start > previous) {
              hidden.add(SourceRange(previous, cell.start));
            }
            cells[(member.start, column)] = pieces(
              cell.start,
              cell.end,
              cell: true,
              header: member.header,
              align: alignments[column],
            );
            previous = cell.end;
          }
          if (previous < member.end) {
            hidden.add(SourceRange(previous, member.end));
          }
        }
        nodes.add(_MarkdownTableGroup(rows, alignments.length, cells));
        cursor = members.last.end;
      } else if (block.kind == 'quote' || block.kind == 'list') {
        nodes.addAll(pieces(cursor, block.start));
        nodes.addAll(pieces(block.start, block.end, block: block));
        cursor = block.end;
      }
    }
    nodes.addAll(pieces(cursor, end));
    _nodes = nodes;
    _structureHidden = mergeRanges(hidden);
    _masked = maskHidden(_canonical, w.start, [
      ...w.displayHidden,
      ..._structureHidden,
    ]);
  }

  void _clearTableSelection() {
    if (!mounted) return;
    _chosen = null;
    // Clear while the old paragraphs are still registered. Clearing after
    // replacing rows mutates Flutter's selectable registry during iteration.
    (_selectionKey.currentState ??
            context.findAncestorStateOfType<SelectionAreaState>())
        ?.selectableRegion
        .clearSelection();
    widget.onPartialSelection?.call(null);
  }

  void _tableChanged() {
    if (!mounted) return;
    // Same-height table slices still change real source geometry. Notify the
    // parent tracker after layout so hidden cells never inherit the old dwell.
    const SizeChangedLayoutNotification().dispatch(context);
    _position();
  }

  int _source(int display, {required bool end}) {
    // Table slices deliberately leave other rows/columns unmounted. Selection
    // notifier offsets count only registered paragraphs, in canonical order.
    final texts = _pieces
        .where(
          (p) =>
              p.image == null &&
              p.key.currentContext?.findRenderObject() is RenderParagraph,
        )
        .toList();
    var displayStart = 0;
    for (var i = 0; i < texts.length; i++) {
      final piece = texts[i];
      final length = piece.prefix.length + piece.end - piece.start;
      if (display < displayStart + length ||
          (end && display == displayStart + length) ||
          i == texts.length - 1) {
        return piece.start +
            (display - displayStart - piece.prefix.length).clamp(
              0,
              piece.end - piece.start,
            );
      }
      displayStart += length;
    }
    return widget.window.start;
  }

  /// A single canonical interval cannot represent disjoint displayed columns.
  /// This is a UI eligibility check, never a filter or read-scope permission.
  bool crossesUnshownTableCells(SourceRange range) => _pieces.any(
    (piece) =>
        piece.tableCell &&
        piece.start < range.end &&
        piece.end > range.start &&
        piece.key.currentContext?.findRenderObject() is! RenderBox,
  );

  void _selected() {
    if ((!widget.embedded && _restoring) || !_notifier.registered) return;
    final range = _notifier.selection.range;
    if (range == null || range.startOffset == range.endOffset) {
      _tableSelectionRejected = false;
      widget.onPartialSelection?.call(null);
      return;
    }
    final from = math.min(range.startOffset, range.endOffset);
    final to = math.max(range.startOffset, range.endOffset);
    final a = _source(from, end: false);
    final b = _source(to, end: true);
    if (b <= a) return;
    if (crossesUnshownTableCells(SourceRange(a, b))) {
      _chosen = null;
      widget.onPartialSelection?.call(null);
      if (!_tableSelectionRejected) {
        _tableSelectionRejected = true;
        if (widget.onSelectionRejected != null) {
          widget.onSelectionRejected!(tableSelectionWarning);
        } else {
          ScaffoldMessenger.maybeOf(
            context,
          )?.showSnackBar(const SnackBar(content: Text(tableSelectionWarning)));
        }
      }
      return;
    }
    _tableSelectionRejected = false;
    _chosen = widget.window.select(
      a - widget.window.start,
      b - widget.window.start,
    );
    widget.onSelection(_chosen!);
    widget.onPartialSelection?.call(_chosen);
  }

  Future<void> _copy() async {
    if (_chosen != null) {
      final source = _chosen!;
      await copyTextForUser(
        context,
        removeHidden(source.text, source.start, [
          ...source.hidden,
          ...widget.window.markupHidden,
          ..._structureHidden,
        ]),
      );
    }
  }

  @override
  void didUpdateWidget(EpubSurface oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.savedHighlights != widget.savedHighlights ||
        oldWidget.highlight != widget.highlight ||
        oldWidget.window != widget.window) {
      _composeHighlights();
    }
    final changed =
        oldWidget.window != widget.window ||
        oldWidget.fontSize != widget.fontSize ||
        oldWidget.options != widget.options ||
        oldWidget.initialOffset != widget.initialOffset ||
        oldWidget.highlight != widget.highlight && widget.highlight != null;
    if (changed) {
      // SelectionArea follows physical edges through relayout. Preserve the
      // canonical selection, then remove those edges before changing geometry.
      _restoring = true;
      _selectionKey.currentState?.selectableRegion.clearSelection();
    }
    if (oldWidget.window != widget.window) {
      _visible = null;
      _chosen = null;
    }
    if (oldWidget.window != widget.window ||
        oldWidget.options.firstLineIndent != widget.options.firstLineIndent) {
      // Cosmetic indentation keeps the same source paragraphs and semantic
      // roots. Replacing their GlobalKeys needlessly deletes/recreates the
      // Windows accessibility subtree while its route is returning.
      _compose(preserveKeys: oldWidget.window == widget.window);
    }
    if (changed) {
      _reveal();
    }
  }

  void _reveal() {
    if (widget.embedded) return;
    _restoring = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scroll.hasClients) return;
      final target =
          widget.highlight?.start ??
          _visible ??
          widget.initialOffset ??
          widget.window.start;
      EpubPiece? found;
      for (final piece in _pieces) {
        if (piece.start <= target) found = piece;
        if (widget.highlight == null &&
            piece.image != null &&
            piece.start == target) {
          found = piece;
          break;
        }
        if (piece.end > target) {
          found = piece;
          break;
        }
      }
      final render = found?.key.currentContext?.findRenderObject();
      final viewport = _viewport.currentContext?.findRenderObject();
      if (render is RenderBox && viewport is RenderBox) {
        var point = Offset.zero;
        if (render is RenderParagraph && found != null) {
          point = render.getOffsetForCaret(
            TextPosition(
              offset: (target - found.start + found.prefix.length).clamp(
                0,
                found.end - found.start + found.prefix.length,
              ),
            ),
            Rect.zero,
          );
        }
        final dy =
            render.localToGlobal(point).dy -
            viewport.localToGlobal(Offset.zero).dy;
        _scroll.jumpTo(
          (_scroll.offset + dy - 24).clamp(0, _scroll.position.maxScrollExtent),
        );
      }
      _restoring = false;
      _position();
    });
  }

  SourceAnchor? anchorAt(double globalY) {
    if (_pieces.isEmpty) {
      final box = context.findRenderObject();
      if (box is RenderBox && box.hasSize) {
        return SourceAnchor(
          widget.window.start,
          box.localToGlobal(Offset.zero).dy,
        );
      }
    }
    for (final piece in _pieces) {
      final render = piece.key.currentContext?.findRenderObject();
      if (render is! RenderBox || !render.hasSize) continue;
      final top = render.localToGlobal(Offset.zero).dy;
      if (top + render.size.height <= globalY) continue;
      var offset = piece.start;
      var y = top;
      if (render is RenderParagraph) {
        final position = render.getPositionForOffset(
          render.globalToLocal(
            Offset(
              render.localToGlobal(Offset.zero).dx + 1,
              math.max(top, globalY) + 1,
            ),
          ),
        );
        offset += (position.offset - piece.prefix.length).clamp(
          0,
          piece.end - piece.start,
        );
        y = render
            .localToGlobal(render.getOffsetForCaret(position, Rect.zero))
            .dy;
      }
      final visual = piece.visual;
      if (visual != null && render.size.height > 0) {
        final fraction = ((globalY - top) / render.size.height)
            .clamp(0.0, 1.0)
            .toDouble();
        return SourceAnchor(
          offset,
          top + render.size.height * fraction,
          visual: visual.at(fraction),
        );
      }
      return SourceAnchor(offset, y);
    }
    return null;
  }

  /// Only whole rendered graphemes inside the viewport count. Cached slivers,
  /// clipped edge lines, generated indentation and image metadata do not count.
  List<SourceRange> visibleRanges(
    Rect viewport, {
    List<Rect> occlusions = const [],
  }) {
    final ranges = <SourceRange>[];
    final canonical = _canonical;
    for (final piece in _pieces) {
      if (piece.image != null) continue;
      final render = piece.key.currentContext?.findRenderObject();
      if (render is! RenderParagraph || !render.hasSize) continue;
      final origin = render.localToGlobal(Offset.zero);
      final bounds = origin & render.size;
      if (!viewport.overlaps(bounds)) continue;
      if (viewport.contains(bounds.topLeft) &&
          viewport.contains(bounds.bottomRight) &&
          !occlusions.any((r) => r.overlaps(bounds))) {
        ranges.add(SourceRange(piece.start, piece.end));
      } else {
        final text = canonical.substring(
          piece.start - widget.window.start,
          piece.end - widget.window.start,
        );
        var offset = 0;
        for (final character in text.characters) {
          final end = offset + character.length;
          final boxes = render.getBoxesForSelection(
            TextSelection(
              baseOffset: offset + piece.prefix.length,
              extentOffset: end + piece.prefix.length,
            ),
          );
          if (boxes.isNotEmpty &&
              boxes.every((box) {
                final rect = box.toRect().shift(origin);
                return viewport.contains(rect.topLeft) &&
                    viewport.contains(rect.bottomRight) &&
                    !occlusions.any((r) => r.overlaps(rect));
              })) {
            ranges.add(SourceRange(piece.start + offset, piece.start + end));
          }
          offset = end;
        }
      }
    }
    final merged = mergeRanges(ranges);
    final bridges = <SourceRange>[];
    for (var i = 0; i + 1 < merged.length; i++) {
      final from = merged[i].end, to = merged[i + 1].start;
      if (removeHidden(
        canonical.substring(
          from - widget.window.start,
          to - widget.window.start,
        ),
        from,
        [...widget.window.markupHidden, ..._structureHidden],
      ).trim().isEmpty) {
        bridges.add(SourceRange(from, to));
      }
    }
    // Paragraph separators are canonical whitespace, not hidden story text.
    return subtractRanges(
      mergeRanges([
        ...bridges,
        for (final range in merged)
          (() {
            var end = range.end;
            final text = canonical;
            while (end < widget.window.start + text.length &&
                const [
                  ' ',
                  '\n',
                  '\r',
                  '\t',
                ].contains(text[end - widget.window.start])) {
              end++;
            }
            return SourceRange(range.start, end);
          })(),
      ]),
      widget.window.hidden,
    );
  }

  int _sourceAtLine(
    RenderParagraph paragraph,
    EpubPiece piece,
    double top,
    double bottom,
  ) {
    // RenderParagraph exposes caret/box geometry but not TextPainter's public
    // getLineBoundary. Find the first logical caret on this rendered line.
    // Logical offsets advance downwards even when visual runs are bidirectional.
    final sample = paragraph.getPositionForOffset(
      Offset(paragraph.size.width / 2, (top + bottom) / 2),
    );
    final lineY = paragraph.getOffsetForCaret(sample, Rect.zero).dy;
    var lo = 0, hi = piece.prefix.length + piece.end - piece.start;
    while (lo < hi) {
      final mid = (lo + hi) ~/ 2;
      final y = paragraph
          .getOffsetForCaret(TextPosition(offset: mid), Rect.zero)
          .dy;
      if (y >= lineY - .25) {
        hi = mid;
      } else {
        lo = mid + 1;
      }
    }
    // The SDK places a caret inside a multi-unit grapheme at its end. A binary
    // probe can therefore find the interior of the preceding line's final
    // emoji. Advance to its boundary instead of storing a split grapheme.
    var boundary = 0;
    for (final grapheme in paragraph.text.toPlainText().characters) {
      final next = boundary + grapheme.length;
      if (lo <= boundary) {
        break;
      }
      if (lo < next) {
        lo = next;
        break;
      }
      boundary = next;
    }
    return piece.start +
        (lo - piece.prefix.length).clamp(0, piece.end - piece.start);
  }

  /// First image continuation or text line that cannot fit completely. Only
  /// the mounted bounded source window is inspected; no new text is requested.
  EpubPageBoundary? pageBoundary(Rect viewport) {
    if (viewport.height <= 1 || viewport.width <= 1) {
      return null;
    }
    for (final piece in _pieces) {
      final render = piece.key.currentContext?.findRenderObject();
      if (render is! RenderBox || !render.hasSize) {
        continue;
      }
      final origin = render.localToGlobal(Offset.zero), top = origin.dy;
      if (top + render.size.height <= viewport.top + .25) {
        continue;
      }
      final visual = piece.visual;
      if (visual != null && render.size.height > 0) {
        if (top >= viewport.bottom - .25) {
          return EpubPageBoundary(
            SourceAnchor(piece.start, top, visual: visual),
            top - viewport.top,
            viewport.bottom,
          );
        }
        if (top + render.size.height > viewport.bottom + .25) {
          final fraction = ((viewport.bottom - top) / render.size.height)
              .clamp(0.0, 1.0)
              .toDouble();
          return EpubPageBoundary(
            SourceAnchor(
              piece.start,
              viewport.bottom,
              visual: visual.at(fraction),
            ),
            viewport.height,
            viewport.bottom,
          );
        }
        continue;
      }
      if (render is! RenderParagraph) {
        continue;
      }
      final boxes =
          render
              .getBoxesForSelection(
                TextSelection(
                  baseOffset: 0,
                  extentOffset: piece.prefix.length + piece.end - piece.start,
                ),
                boxHeightStyle: ui.BoxHeightStyle.max,
              )
              .map((box) => box.toRect())
              .toList()
            ..sort((a, b) => a.top.compareTo(b.top));
      final lines = <(double, double)>[];
      for (final box in boxes) {
        if (lines.isNotEmpty && (lines.last.$1 - box.top).abs() < .25) {
          final previous = lines.removeLast();
          lines.add((previous.$1, math.max(previous.$2, box.bottom)));
        } else {
          lines.add((box.top, box.bottom));
        }
      }
      for (final line in lines) {
        final lineTop = origin.dy + line.$1, lineBottom = origin.dy + line.$2;
        if (lineBottom <= viewport.bottom + .25) {
          continue;
        }
        final source = _sourceAtLine(render, piece, line.$1, line.$2);
        if (lineTop <= viewport.top + .5) {
          // Oversized glyph lines still make pixel progress instead of showing
          // a blank page forever. No partially visible glyph gains read scope.
          return EpubPageBoundary(
            SourceAnchor(source, viewport.bottom),
            viewport.height,
            viewport.bottom,
          );
        }
        return EpubPageBoundary(
          SourceAnchor(source, lineTop),
          lineTop - viewport.top,
          math.min(lineTop, viewport.bottom),
        );
      }
    }
    return null;
  }

  Offset? pointForAnchor(SourceAnchor anchor) {
    final visual = anchor.visual;
    if (visual != null) {
      for (final piece in _pieces) {
        if (piece.visual == null || !piece.visual!.sameImage(visual)) {
          continue;
        }
        final render = piece.key.currentContext?.findRenderObject();
        if (render is RenderBox && render.hasSize) {
          return render.localToGlobal(
            Offset(0, render.size.height * visual.fraction),
          );
        }
      }
      return null;
    }
    return pointForSource(anchor.offset);
  }

  Offset? pointForSource(int source) {
    if (_pieces.isEmpty &&
        source >= widget.window.start &&
        source <= widget.window.start + _canonical.length) {
      final box = context.findRenderObject();
      if (box is RenderBox && box.hasSize) {
        return box.localToGlobal(Offset.zero);
      }
    }
    // Table borders/delimiter rows have canonical syntax but no selectable
    // glyph. Restore a syntax-only anchor to its adjacent visible cell; never
    // jump across body text belonging to an unmounted row or column slice.
    EpubPiece? previous;
    for (final piece in _pieces) {
      if (source < piece.start) {
        if (source >= widget.window.start &&
            removeHidden(
              _canonical.substring(
                source - widget.window.start,
                piece.start - widget.window.start,
              ),
              source,
              [...widget.window.markupHidden, ..._structureHidden],
            ).trim().isEmpty) {
          final render = piece.key.currentContext?.findRenderObject();
          if (render is RenderParagraph && render.hasSize) {
            return render.localToGlobal(
              render.getOffsetForCaret(
                TextPosition(offset: piece.prefix.length),
                Rect.zero,
              ),
            );
          }
        }
        return null;
      }
      if (source > piece.end) {
        previous = piece;
        continue;
      }
      final render = piece.key.currentContext?.findRenderObject();
      if (render is! RenderBox || !render.hasSize) continue;
      var point = Offset.zero;
      if (render is RenderParagraph) {
        point = render.getOffsetForCaret(
          TextPosition(
            offset: (source - piece.start + piece.prefix.length).clamp(
              0,
              piece.end - piece.start + piece.prefix.length,
            ),
          ),
          Rect.zero,
        );
      }
      return render.localToGlobal(point);
    }
    if (previous != null &&
        source <= widget.window.start + _canonical.length &&
        removeHidden(
          _canonical.substring(
            previous.end - widget.window.start,
            source - widget.window.start,
          ),
          previous.end,
          [...widget.window.markupHidden, ..._structureHidden],
        ).trim().isEmpty) {
      final render = previous.key.currentContext?.findRenderObject();
      if (render is RenderParagraph && render.hasSize) {
        return render.localToGlobal(
          render.getOffsetForCaret(
            TextPosition(
              offset: previous.prefix.length + previous.end - previous.start,
            ),
            Rect.zero,
          ),
        );
      }
    }
    return null;
  }

  Widget _body() => SelectionListener(
    selectionNotifier: _notifier,
    child: Builder(
      builder: (context) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (_pieces.isEmpty)
            SizedBox(
              height: 64,
              child: Center(
                child: Text(
                  widget.window.hidden.isNotEmpty ? '本段内容已过滤' : '本段为空白',
                ),
              ),
            ),
          for (final node in _nodes)
            if (node is _MarkdownTableGroup)
              MarkdownSourceTable(
                key: ValueKey(('markdown-table', node.rows.first.start)),
                rows: node.rows,
                columns: node.columns,
                focusOffset: widget.highlight?.start ?? widget.initialOffset,
                onPageChanged: _tableChanged,
                onBeforePageChange: _clearTableSelection,
                cellBuilder: (context, row, column) => Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    for (final piece
                        in node.pieces[(row.start, column)] ??
                            const <EpubPiece>[])
                      if (piece.image != null)
                        SelectionContainer.disabled(child: _image(piece))
                      else
                        _paragraph(context, piece),
                  ],
                ),
              )
            else if (node is EpubPiece && node.image != null)
              SelectionContainer.disabled(child: _image(node))
            else if (node is EpubPiece)
              _paragraph(context, node),
        ],
      ),
    ),
  );

  Widget _image(EpubPiece piece) {
    if (widget.window.markdownResources != null) {
      return MarkdownImage(
        key: piece.key,
        access: widget.window.markdownResources!,
        target: piece.image!,
      );
    }
    final image = EpubImage(
      key: piece.key,
      epub: widget.window.epubPath!,
      resource: piece.image!,
    );
    final links = _linkIndex.overlapping(piece.start, piece.end).toList();
    if (widget.onLink == null || links.isEmpty) return image;
    return Semantics(
      button: true,
      label: '打开书内图片链接',
      child: InkWell(
        onTap: () => widget.onLink?.call(links.first),
        child: image,
      ),
    );
  }

  void _position() {
    if (_restoring || !mounted) return;
    final viewport = _viewport.currentContext?.findRenderObject();
    if (viewport is! RenderBox) return;
    final top = viewport.localToGlobal(Offset.zero).dy;
    for (final piece in _pieces) {
      final render = piece.key.currentContext?.findRenderObject();
      if (render is! RenderBox || !render.hasSize) continue;
      if (render.localToGlobal(Offset(0, render.size.height)).dy <= top) {
        continue;
      }
      var offset = piece.start;
      if (render is RenderParagraph) {
        offset +=
            (render
                        .getPositionForOffset(
                          render.globalToLocal(
                            Offset(
                              render.localToGlobal(Offset.zero).dx + 1,
                              top + 1,
                            ),
                          ),
                        )
                        .offset -
                    piece.prefix.length)
                .clamp(0, piece.end - piece.start);
      }
      _visible = offset;
      widget.onPosition?.call(offset);
      break;
    }
  }

  TextSpan _span(EpubPiece piece) {
    final text = _masked;
    final boundaries = <int>{piece.start, piece.end};
    final links = widget.onLink == null
        ? <EpubLinkSpan>[]
        : _linkIndex
              .overlapping(piece.start, piece.end)
              .where((l) => l.end > l.start)
              .toList();
    for (final link in links) {
      boundaries.add(link.start.clamp(piece.start, piece.end));
      boundaries.add(link.end.clamp(piece.start, piece.end));
    }
    for (final r in widget.window.presentation) {
      if (r.start > piece.start && r.start < piece.end) boundaries.add(r.start);
      if (r.end > piece.start && r.end < piece.end) boundaries.add(r.end);
    }
    final highlights = _highlightIndex
        .overlapping(piece.start, piece.end)
        .toList();
    for (final range in highlights) {
      boundaries.add(range.start);
      boundaries.add(range.end);
    }
    final sorted = boundaries.toList()..sort();
    var cursor = 0;
    bool marked(int offset) {
      while (cursor < highlights.length && highlights[cursor].end <= offset) {
        cursor++;
      }
      return cursor < highlights.length && highlights[cursor].start <= offset;
    }

    var linkCursor = 0;
    TextSpan segment(int a, int b) {
      EpubLinkSpan? link;
      while (linkCursor < links.length && links[linkCursor].end <= a) {
        linkCursor++;
      }
      if (linkCursor < links.length && links[linkCursor].start <= a) {
        link = links[linkCursor];
      }
      final chosen = link;
      final initial = _textStyle(_style(a), highlight: marked(a));
      final style = piece.tableHeader
          ? initial.copyWith(fontWeight: FontWeight.bold)
          : initial;
      return TextSpan(
        text: text.substring(a - widget.window.start, b - widget.window.start),
        style: chosen == null
            ? style
            : style.copyWith(decoration: TextDecoration.underline),
        mouseCursor: chosen == null ? null : SystemMouseCursors.click,
        recognizer: chosen == null
            ? null
            : _recognizers.putIfAbsent(
                chosen.id,
                () =>
                    TapGestureRecognizer()
                      ..onTap = () => widget.onLink?.call(chosen),
              ),
      );
    }

    return TextSpan(
      children: [
        if (piece.prefix.isNotEmpty) TextSpan(text: piece.prefix),
        for (var i = 0; i + 1 < sorted.length; i++)
          segment(sorted[i], sorted[i + 1]),
      ],
    );
  }

  TextStyle _textStyle(EpubStyle style, {bool highlight = false}) => TextStyle(
    fontSize: widget.fontSize * style.scale,
    fontFamily: widget.options.family,
    fontFamilyFallback: widget.options.fallbacks,
    height: style.height * widget.options.lineHeight / 1.8,
    fontWeight: style.bold ? FontWeight.bold : FontWeight.normal,
    fontStyle: style.italic ? FontStyle.italic : FontStyle.normal,
    color: WindowAppearance.of(context).foreground(
      Color(
        widget.options.foreground ??
            (highlight ? 0xff343c39 : style.color) ??
            0xff343c39,
      ),
    ),
    decoration: highlight || style.underline
        ? TextDecoration.underline
        : TextDecoration.none,
    backgroundColor: highlight
        ? WindowAppearance.of(context).background(
            widget.options.foreground == null
                ? const Color(0xffffe6a1)
                : Color.lerp(
                    Color(widget.options.background!),
                    Color(widget.options.foreground!),
                    .14,
                  )!,
          )
        : null,
  );

  Widget _paragraph(BuildContext context, EpubPiece piece) {
    final style = _style(piece.start);
    final paragraph = Padding(
      padding: EdgeInsets.only(
        bottom: piece.tableCell || piece.markdown != null
            ? 0
            : piece.end == widget.window.start + _trimmedLength &&
                  !widget.window.endsParagraph
            ? 0
            : widget.fontSize * widget.options.paragraphGap,
        top: style.bold && style.scale > 1 ? widget.fontSize * .4 : 0,
      ),
      child: SourceHighlights(
        textKey: piece.key,
        fillColor: widget.options.background == null
            ? null
            : Color.lerp(
                Color(widget.options.background!),
                Color(widget.options.foreground!),
                .14,
              ),
        lineColor: widget.options.foreground == null
            ? null
            : Color(widget.options.foreground!),
        sourceStart: piece.start,
        prefixLength: piece.prefix.length,
        ranges: _savedHighlightIndex
            .overlapping(piece.start, piece.end)
            .toList(),
        child: RichText(
          key: piece.key,
          text: TextSpan(style: _textStyle(style), children: [_span(piece)]),
          textAlign: switch (piece.align ?? style.align) {
            'center' => TextAlign.center,
            'right' => TextAlign.right,
            'justify' => TextAlign.justify,
            _ => TextAlign.left,
          },
          textScaler: MediaQuery.textScalerOf(context),
          selectionRegistrar: SelectionContainer.maybeOf(context),
          selectionColor: WindowAppearance.of(context)
              .background(const Color(0x6656a68b)),
        ),
      ),
    );
    if (piece.markdown?.kind == 'quote' ||
        (piece.markdown?.quoteDepth ?? 0) > 0) {
      return Container(
        key: ValueKey('markdown-quote-${piece.start}'),
        margin: EdgeInsets.only(
          left:
              widget.fontSize *
              .4 *
              ((piece.markdown!.quoteDepth > 0
                      ? piece.markdown!.quoteDepth
                      : piece.markdown!.depth) -
                  1),
          bottom: 4,
        ),
        padding: const EdgeInsets.only(left: 12, top: 4, bottom: 4),
        decoration: BoxDecoration(
          border: Border(
            left: BorderSide(
              width: 3,
              color: Theme.of(context).colorScheme.outlineVariant,
            ),
          ),
        ),
        child: paragraph,
      );
    }
    return paragraph;
  }

  @override
  Widget build(BuildContext context) => widget.embedded
      ? Align(
          alignment: Alignment.topCenter,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 840),
            child: Padding(
              padding: EdgeInsets.symmetric(horizontal: widget.options.margin),
              child: _body(),
            ),
          ),
        )
      : ReadingCanvas(
          options: widget.options,
          child: Scrollbar(
            controller: _scroll,
            child: KeyedSubtree(
              key: _viewport,
              child: SingleChildScrollView(
                key: const ValueKey('epub-scroll'),
                controller: _scroll,
                padding: EdgeInsets.symmetric(
                  horizontal: widget.options.margin,
                  vertical: 28,
                ),
                child: Actions(
                  actions: {
                    CopySelectionTextIntent:
                        CallbackAction<CopySelectionTextIntent>(
                          onInvoke: (_) {
                            unawaited(_copy());
                            return null;
                          },
                        ),
                  },
                  child: SelectionArea(
                    key: _selectionKey,
                    contextMenuBuilder: (context, state) =>
                        AdaptiveTextSelectionToolbar.buttonItems(
                          anchors: state.contextMenuAnchors,
                          buttonItems: [
                            for (final item in state.contextMenuButtonItems)
                              item.type == ContextMenuButtonType.copy
                                  ? ContextMenuButtonItem(
                                      type: ContextMenuButtonType.copy,
                                      onPressed: () {
                                        unawaited(_copy());
                                        state.hideToolbar();
                                      },
                                    )
                                  : item,
                          ],
                        ),
                    child: Align(
                      alignment: Alignment.topCenter,
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 792),
                        child: _body(),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );

  @override
  void dispose() {
    for (final r in _recognizers.values) {
      r.dispose();
    }
    _scroll.removeListener(_position);
    _scroll.dispose();
    _notifier.removeListener(_selected);
    _notifier.dispose();
    super.dispose();
  }
}

class EpubImage extends StatefulWidget {
  const EpubImage({super.key, required this.epub, required this.resource});
  final String epub, resource;
  @override
  State<EpubImage> createState() => _EpubImageState();
}

// Keep the isolate closure out of State's lexical context. Otherwise Dart can
// capture an unsendable widget/scroll context along with the three path strings.
Future<File> _loadEpubImage(String epub, String resource, String target) async {
  final path = await Isolate.run(() async {
    if (!await File(target).exists()) {
      await EpubSource.extractImage(epub, resource, target);
    }
    return target;
  });
  return File(path);
}

class _EpubImageState extends State<EpubImage> {
  ScrollPosition? _position;
  Future<File>? _file;
  // Keep only pending work. A completed future can retain the async zone of
  // an earlier view/test even after all images have been disposed.
  static Future<void>? _queue;
  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _position?.removeListener(_check);
    _position = Scrollable.maybeOf(context)?.position;
    _position?.addListener(_check);
    WidgetsBinding.instance.addPostFrameCallback((_) => _check());
  }

  void _check() {
    if (!mounted) return;
    final box = context.findRenderObject();
    if (box is! RenderBox || !box.hasSize) return;
    final y = box.localToGlobal(Offset.zero).dy;
    final near =
        y + box.size.height > -200 &&
        y < MediaQuery.sizeOf(context).height + 200;
    if (near && _file == null) {
      final epub = widget.epub;
      final resource = widget.resource;
      final normalized = p.posix.normalize(resource);
      if (normalized != resource ||
          resource.startsWith('/') ||
          resource.startsWith('../') ||
          resource.contains('\\') ||
          resource.contains(':')) {
        return;
      }
      final target = p.join(
        File(epub).parent.path,
        '.bandu-epub-cache',
        p.basename(epub),
        resource,
      );
      final pending = _queue;
      final load = pending == null
          ? _loadEpubImage(epub, resource, target)
          : pending.then((_) => _loadEpubImage(epub, resource, target));
      late final Future<void> settled;
      void release() {
        if (identical(_queue, settled)) _queue = null;
      }

      settled = load.then<void>(
        (_) => release(),
        onError: (Object _, StackTrace _) => release(),
      );
      _queue = settled;
      setState(() {
        _file = load;
      });
    } else if (!near && _file != null) {
      setState(() {
        _file = null;
      });
    }
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final height = math.min(
        constraints.maxWidth / .75,
        MediaQuery.sizeOf(context).height * .78,
      );
      return SizedBox(
        height: height,
        child: _file == null
            ? null
            : FutureBuilder<File>(
                future: _file,
                builder: (context, snapshot) {
                  if (snapshot.hasError) {
                    return const Center(child: Text('图片暂无法显示（资源缺失或格式不支持）'));
                  }
                  if (!snapshot.hasData) {
                    return const Center(child: Text('图片加载中…'));
                  }
                  final image = ResizeImage(
                    FileImage(snapshot.data!),
                    width: 1024,
                    height: 1536,
                    policy: ResizeImagePolicy.fit,
                    allowUpscaling: false,
                  );
                  return Padding(
                    padding: const EdgeInsets.only(bottom: 24),
                    child: InkWell(
                      onTap: () => showDialog<void>(
                        context: context,
                        builder: (context) => Dialog(
                          child: Stack(
                            children: [
                              Positioned.fill(
                                child: InteractiveViewer(
                                  minScale: .5,
                                  maxScale: 4,
                                  child: Image(
                                    image: image,
                                    fit: BoxFit.contain,
                                  ),
                                ),
                              ),
                              Positioned(
                                right: 0,
                                top: 0,
                                child: IconButton(
                                  onPressed: () => Navigator.pop(context),
                                  icon: const Icon(Icons.close),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                      child: Image(
                        image: image,
                        fit: BoxFit.contain,
                        errorBuilder: (_, _, _) =>
                            const Center(child: Text('图片解码失败')),
                      ),
                    ),
                  );
                },
              ),
      );
    },
  );
  @override
  void dispose() {
    _position?.removeListener(_check);
    super.dispose();
  }
}
