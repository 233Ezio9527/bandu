import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';

import '../core/text_blocks.dart';
import '../core/read_scope.dart';
import '../core/highlight_index.dart';
import 'epub_surface.dart';
import 'window_appearance.dart';

/// A bounded, contiguous source window keeps native selection across storage
/// blocks. It deliberately does not create a TextSpan for the entire book.
class ReaderSurface extends StatefulWidget {
  const ReaderSurface({
    super.key,
    required this.window,
    required this.onSelection,
    this.fontSize = 20,
    this.highlight,
    this.savedHighlights = const [],
    this.initialOffset,
    this.onPosition,
  });
  final ReadingWindow window;
  final ValueChanged<SourceSelection> onSelection;
  final double fontSize;
  final SourceSelection? highlight;
  final List<SourceRange> savedHighlights;
  final int? initialOffset;
  final ValueChanged<int>? onPosition;

  @override
  State<ReaderSurface> createState() => _ReaderSurfaceState();
}

class _ReaderSurfaceState extends State<ReaderSurface> {
  final _scroll = ScrollController();
  final _textKey = GlobalKey();
  final _viewportKey = GlobalKey();
  int? _visibleOffset;
  bool _restoring = true;

  @override
  void initState() {
    super.initState();
    _scroll.addListener(_reportPosition);
    _scheduleReveal();
  }

  @override
  void didUpdateWidget(ReaderSurface oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.window != widget.window && _scroll.hasClients) {
      _restoring = true;
      _visibleOffset = null;
      _scroll.jumpTo(0);
    }
    if (oldWidget.highlight != widget.highlight ||
        oldWidget.fontSize != widget.fontSize ||
        oldWidget.window != widget.window) {
      _scheduleReveal();
    }
  }

  void _scheduleReveal() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scroll.hasClients) return;
      final candidate = widget.highlight;
      final highlightedOffset =
          candidate != null &&
              candidate.bookId == widget.window.bookId &&
              candidate.start >= widget.window.start &&
              candidate.start < widget.window.start + widget.window.text.length
          ? candidate.start
          : null;
      final absolute =
          highlightedOffset ?? _visibleOffset ?? widget.initialOffset;
      if (absolute == null) {
        _restoring = false;
        _reportPosition();
        return;
      }
      final offset = absolute - widget.window.start;
      if (offset < 0 || offset > widget.window.text.length) {
        _restoring = false;
        _reportPosition();
        return;
      }
      final y = _editable()
          ?.getLocalRectForCaret(TextPosition(offset: offset))
          .top;
      if (y != null) {
        _scroll.jumpTo(
          (y + (highlightedOffset == null ? 28 : -40)).clamp(
            0,
            _scroll.position.maxScrollExtent,
          ),
        );
      }
      _restoring = false;
      _reportPosition();
    });
  }

  RenderEditable? _editable() {
    RenderEditable? editable;
    void visit(RenderObject object) {
      if (object is RenderEditable) {
        editable = object;
        return;
      }
      object.visitChildren(visit);
    }

    final root = _textKey.currentContext?.findRenderObject();
    if (root != null) visit(root);
    return editable;
  }

  void _reportPosition() {
    if (!mounted || _restoring || widget.onPosition == null) return;
    final viewport = _viewportKey.currentContext?.findRenderObject();
    final editable = _editable();
    if (viewport is! RenderBox || editable == null || !editable.hasSize) return;
    final point = Offset(
      editable.localToGlobal(Offset.zero).dx + 1,
      viewport.localToGlobal(Offset.zero).dy + 1,
    );
    final local = editable.getPositionForPoint(point).offset;
    _visibleOffset = widget.window.start + local;
    widget.onPosition!(_visibleOffset!);
  }

  TextSpan _text() {
    final text = widget.window.text;
    final highlight = widget.highlight;
    final spans = <InlineSpan>[];
    var cursor = 0;
    final ranges = SourceHighlightIndex([
      ...widget.savedHighlights,
      if (highlight != null && highlight.bookId == widget.window.bookId)
        SourceRange(highlight.start, highlight.end),
    ]).overlapping(widget.window.start, widget.window.start + text.length);
    for (final range in ranges) {
      final from = range.start - widget.window.start;
      final to = range.end - widget.window.start;
      spans.add(TextSpan(text: text.substring(cursor, from)));
      spans.add(
        TextSpan(
          text: text.substring(from, to),
          style: TextStyle(
            backgroundColor: WindowAppearance.of(context)
                .background(const Color(0xffffe6a1)),
            decoration: TextDecoration.underline,
          ),
        ),
      );
      cursor = to;
    }
    spans.add(TextSpan(text: text.substring(cursor)));
    return TextSpan(children: spans);
  }

  @override
  void dispose() {
    _scroll.removeListener(_reportPosition);
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) =>
      widget.window.epubPath != null || widget.window.markdownResources != null
      ? EpubSurface(
          window: widget.window,
          fontSize: widget.fontSize,
          onSelection: widget.onSelection,
          highlight: widget.highlight,
          savedHighlights: widget.savedHighlights,
          initialOffset: widget.initialOffset,
          onPosition: widget.onPosition,
        )
      : Scrollbar(
          controller: _scroll,
          child: KeyedSubtree(
            key: _viewportKey,
            child: SingleChildScrollView(
              key: const ValueKey('text-scroll'),
              controller: _scroll,
              padding: EdgeInsets.symmetric(
                horizontal: MediaQuery.sizeOf(context).width < 600 ? 24 : 48,
                vertical: 28,
              ),
              child: Align(
                alignment: Alignment.topCenter,
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 792),
                  child: SelectableText.rich(
                    _text(),
                    key: _textKey,
                    style: TextStyle(
                      fontSize: widget.fontSize,
                      height: 1.8,
                      color: WindowAppearance.of(context)
                          .foreground(const Color(0xff343c39)),
                    ),
                    onSelectionChanged: (selection, cause) {
                      if (selection.isValid && !selection.isCollapsed) {
                        widget.onSelection(
                          widget.window.select(
                            selection.baseOffset,
                            selection.extentOffset,
                          ),
                        );
                      }
                    },
                  ),
                ),
              ),
            ),
          ),
        );
}
