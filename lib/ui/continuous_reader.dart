import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/rendering.dart' show ScrollCacheExtent;
import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/services.dart';

import 'copy_text.dart';

import '../core/epub_source.dart';
import '../core/epub_visual_position.dart';
import '../core/epub_navigation.dart';
import '../core/text_blocks.dart';
import '../core/read_scope.dart';
import '../data/reader_store.dart';
import '../diagnostics/ordinary_performance.dart';
import '../data/highlight_ranges.dart';
import 'epub_surface.dart';
import 'reading_canvas.dart';
import 'reader_stationery.dart';
import '../data/reading_options.dart';
import '../data/reader_experience.dart';
import 'volume_page_keys.dart';

/// A chapter is a lazy pair of slivers around the restored source position.
/// Database batches are implementation details, never user-facing pages.
class ContinuousReader extends StatefulWidget
    implements OrdinaryReaderViewport {
  const ContinuousReader({
    super.key,
    required this.store,
    required this.bookId,
    required this.chapter,
    required this.firstOrdinal,
    required this.lastOrdinal,
    required this.targetOrdinal,
    required this.targetOffset,
    required this.fontSize,
    required this.onSelection,
    required this.onPosition,
    required this.onError,
    this.highlight,
    this.marksRevision = 0,
    this.onVisible,
    this.onRead,
    this.active = true,
    this.options = const ReadingOptions(),
    this.occlusions,
    this.onReadingActive,
    this.layoutRevision,
    this.onLink,
    this.targetVisual,
    this.onVisualPosition,
    this.experience = const ReaderExperience(),
    this.onPageTurn,
    this.onChapterTurn,
    this.hasPreviousChapter = false,
    this.hasNextChapter = false,
    this.onCenterTap,
    this.onSelectionRejected,
  });
  final ReaderStore store;
  final ValueChanged<EpubLinkSpan>? onLink;
  final int bookId, firstOrdinal, lastOrdinal, targetOrdinal, targetOffset;
  final ChapterEntry chapter;
  final double fontSize;
  final ReadingOptions options;
  final SourceSelection? highlight;
  final int marksRevision;
  final ValueChanged<SourceSelection> onSelection;
  final ValueChanged<String>? onSelectionRejected;
  final ValueChanged<int> onPosition;
  final EpubVisualPosition? targetVisual;
  final ValueChanged<EpubVisualPosition?>? onVisualPosition;
  final ReaderExperience experience;
  final VoidCallback? onPageTurn;
  final VoidCallback? onCenterTap;
  final Future<void> Function(int)? onChapterTurn;
  final bool hasPreviousChapter, hasNextChapter;
  final ValueChanged<String> onError;
  final ValueChanged<List<SourceRange>>? onVisible, onRead;
  final bool active;
  final List<Rect> Function()? occlusions;
  final ValueChanged<bool>? onReadingActive;
  final Object? layoutRevision;
  @override
  State<ContinuousReader> createState() => _ContinuousReaderState();
}

class _ContinuousReaderState extends State<ContinuousReader>
    with WidgetsBindingObserver {
  var _scroll = ScrollController();
  var _center = GlobalKey();
  int _scrollLayout = 0, _restoreEpoch = 0;
  final _viewport = GlobalKey();
  final _area = GlobalKey<SelectionAreaState>();
  final _pageFocus = FocusNode(debugLabel: 'novel page input');
  late final VolumePageKeys _volume;
  final _previousPages = <SourceAnchor>[];
  int _pageLayoutEpoch = 0;
  bool _turningPage = false,
      _pointerHeld = false,
      _hadSelectionOnPointerDown = false;
  double? _pageClipHeight;
  EpubPageBoundary? _nextPage;
  bool _pageReadyReported = false;
  bool _pageWaiting = false;
  bool get _pageDataLoading =>
      _bodies.values.any((key) => key.currentState == null);
  bool get _paged => widget.experience.readingMode == 'paged';
  final _bodies = <int, GlobalKey<EpubSurfaceState>>{};
  final _ranges = <int, SourceSelection>{};
  late int _origin = (widget.targetOrdinal - widget.firstOrdinal) ~/ 2;
  late int _initialOffset = widget.targetOffset;
  late EpubVisualPosition? _initialVisual = widget.targetVisual;
  late final int _count = (widget.lastOrdinal - widget.firstOrdinal) ~/ 2 + 1;
  bool _restored = false;
  // An opening target near the chapter end cannot always be placed at the
  // viewport top. Saving that earlier visible line would move the bookmark
  // backwards on every reopen despite no reading interaction.
  bool _preserveOpeningOffset = true;
  bool _openingVisualRejected = false;
  bool _adjusting = false;
  bool _restoreScheduled = false, _positionScheduled = false;
  Timer? _selectionTimer;
  int _selectionRequest = 0;
  bool _rejectingSelection = false;
  SourceSelection? _chosen;
  SourceAnchor? _anchor;
  double? _anchorViewportTop;
  List<Object>? _geometry;
  Size? _viewportSize;
  List<SourceRange> _visible = const [];
  bool _lifecycleActive = true;
  late final _dwell = StableReadTracker(
    (ranges) => widget.onRead?.call(ranges),
  );

  @override
  void initState() {
    super.initState();
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    _lifecycleActive =
        lifecycle == null || lifecycle == AppLifecycleState.resumed;
    WidgetsBinding.instance.addObserver(this);
    _scroll.addListener(_position);
    FocusManager.instance.addEarlyKeyEventHandler(_pageKey);
    _volume = VolumePageKeys(
      available: () =>
          widget.experience.volumePageTurns &&
          widget.active &&
          _restored &&
          !_turningPage &&
          !_pageWaiting &&
          !_pointerHeld &&
          _ranges.isEmpty,
      onTurn: _turnPage,
      onError: widget.onError,
    );
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _lifecycleActive = state == AppLifecycleState.resumed;
    if (!_lifecycleActive) {
      _pageWaiting = false;
    }
    // Backgrounding may suspend frames before the parent's active=false can
    // reach this widget. Cancel synchronously, then restart after resume layout.
    _dwell.update(const [], active: false);
    if (_lifecycleActive) {
      _position();
      WidgetsBinding.instance.scheduleFrame();
    }
  }

  SourceAnchor? _capture() {
    final viewport = _viewport.currentContext?.findRenderObject();
    if (viewport is! RenderBox) return null;
    return _captureAt(viewport.localToGlobal(Offset.zero).dy);
  }

  SourceAnchor? _captureAt(double y) {
    final ordered = _bodies.keys.toList()..sort();
    for (final i in ordered) {
      final state = _bodies[i]?.currentState;
      final box = state?.context.findRenderObject();
      if (box is! RenderBox ||
          !box.hasSize ||
          box.localToGlobal(Offset(0, box.size.height)).dy <= y) {
        continue;
      }
      return state?.anchorAt(y + 1);
    }
    return null;
  }

  void _position() {
    if (!_restored ||
        _adjusting ||
        _turningPage ||
        !mounted ||
        _positionScheduled) {
      return;
    }
    _positionScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _positionScheduled = false;
      if (mounted && !_adjusting && !_turningPage) _report();
    });
  }

  void _report() {
    _volume.update();
    if (_pageWaiting &&
        !_pageDataLoading &&
        widget.active &&
        _lifecycleActive) {
      setState(() => _pageWaiting = false);
      unawaited(_turnPage(1));
      return;
    }
    _anchor = _capture();
    if (_anchor != null) {
      widget.onPosition(
        _preserveOpeningOffset ? _initialOffset : _anchor!.offset,
      );
      widget.onVisualPosition?.call(
        _preserveOpeningOffset && !_openingVisualRejected
            ? _initialVisual ?? _anchor!.visual
            : _anchor!.visual,
      );
    }
    final viewport = _viewport.currentContext?.findRenderObject();
    if (viewport is! RenderBox || !viewport.hasSize) return;
    final fullRect = viewport.localToGlobal(Offset.zero) & viewport.size;
    if (_anchor != null) _anchorViewportTop = fullRect.top;
    _nextPage = _paged ? _findNextPage(fullRect) : null;
    final clipHeight = _paged
        ? ((_nextPage?.visibleBottom ?? fullRect.bottom) - fullRect.top)
              .clamp(0.0, fullRect.height)
              .toDouble()
        : null;
    if (((_pageClipHeight ?? fullRect.height) - (clipHeight ?? fullRect.height))
                .abs() >
            .25 ||
        _paged && !_pageReadyReported) {
      setState(() {
        _pageClipHeight = clipHeight;
        _pageReadyReported = true;
      });
    }
    final rect = Rect.fromLTWH(
      fullRect.left,
      fullRect.top,
      fullRect.width,
      clipHeight ?? fullRect.height,
    );
    final covered = widget.occlusions?.call() ?? const <Rect>[];
    final geometry = <Object>[
      rect,
      ...covered,
      _scroll.offset,
      widget.fontSize,
      widget.options,
      for (final key in _bodies.values) ...[
        key,
        if (key.currentContext?.findRenderObject() case final RenderBox box
            when box.hasSize)
          (box.localToGlobal(Offset.zero), box.size),
      ],
    ];
    if (!listEquals(_geometry, geometry)) {
      _geometry = geometry;
      _visible = mergeRanges(
        _bodies.values.expand(
          (key) =>
              key.currentState?.visibleRanges(rect, occlusions: covered) ??
              <SourceRange>[],
        ),
      );
    }
    widget.onVisible?.call(_visible);
    widget.onReadingActive?.call(
      widget.active &&
          _lifecycleActive &&
          !_scroll.position.isScrollingNotifier.value,
    );
    _dwell.update(
      _visible,
      active:
          widget.active &&
          _lifecycleActive &&
          !_scroll.position.isScrollingNotifier.value,
    );
  }

  T _measureBoundary<T>(String kind, Rect rect, T Function() work) {
    final observer = OrdinaryPerformance.current;
    if (observer == null) return work();
    return observer.measureBoundary(kind, {
      'bookId': widget.bookId,
      'chapterStart': widget.chapter.start,
      'chapterEnd': widget.chapter.end,
      'mountedGroups': _bodies.length,
      'viewportHeight': rect.height,
      'viewportWidth': rect.width,
    }, work);
  }

  EpubPageBoundary? _findNextPage(Rect rect) => _measureBoundary(
    'forward-boundary-search',
    rect,
    () => _computeNextPage(rect),
  );

  EpubPageBoundary? _computeNextPage(Rect rect) {
    final ordered = _bodies.keys.toList()..sort();
    for (final group in ordered) {
      final next = _bodies[group]?.currentState?.pageBoundary(rect);
      if (next != null && next.advance > .5) {
        if (next.advance <= rect.height + math.max(128, widget.fontSize * 8)) {
          return next;
        }
        return null;
      }
    }
    return null;
  }

  bool _sourceEndsIn(Rect rect) => _measureBoundary(
    'source-end-probe',
    rect,
    () => _computeSourceEndsIn(rect),
  );

  bool _computeSourceEndsIn(Rect rect) {
    final last = _bodies[_count - 1]?.currentState;
    final box = last?.context.findRenderObject();
    return last != null &&
        box is RenderBox &&
        box.hasSize &&
        box.localToGlobal(Offset.zero).dy < rect.bottom &&
        last.pageBoundary(rect) == null;
  }

  bool get _editing {
    final context = FocusManager.instance.primaryFocus?.context;
    return context?.widget is EditableText ||
        context?.widget is TextField ||
        context?.findAncestorWidgetOfExactType<TextField>() != null ||
        context?.findAncestorWidgetOfExactType<EditableText>() != null;
  }

  KeyEventResult _pageKey(KeyEvent event) {
    if (!_paged ||
        !mounted ||
        !widget.active ||
        !_lifecycleActive ||
        !_pageFocus.hasFocus ||
        _editing ||
        _ranges.isNotEmpty ||
        _pointerHeld) {
      return KeyEventResult.ignored;
    }
    final keyboard = HardwareKeyboard.instance;
    if (keyboard.isControlPressed ||
        keyboard.isAltPressed ||
        keyboard.isMetaPressed) {
      return KeyEventResult.ignored;
    }
    final key = event.logicalKey;
    if (keyboard.isShiftPressed && key != LogicalKeyboardKey.space) {
      return KeyEventResult.ignored;
    }
    final direction =
        key == LogicalKeyboardKey.pageUp ||
            key == LogicalKeyboardKey.arrowLeft ||
            key == LogicalKeyboardKey.space && keyboard.isShiftPressed
        ? -1
        : key == LogicalKeyboardKey.pageDown ||
              key == LogicalKeyboardKey.arrowRight ||
              key == LogicalKeyboardKey.space
        ? 1
        : 0;
    if (direction == 0) {
      return KeyEventResult.ignored;
    }
    if (event is KeyDownEvent && !_turningPage) {
      unawaited(_turnPage(direction));
    }
    return KeyEventResult.handled;
  }

  void _clearPageCache() {
    _pageLayoutEpoch++;
    _pageWaiting = false;
    _previousPages.clear();
    _nextPage = null;
    _pageClipHeight = null;
    _pageReadyReported = false;
  }

  Offset? _pointForAnchor(SourceAnchor anchor) {
    if (anchor.visual == null) {
      // A group's trailing whitespace can map its exclusive end to the last
      // caret. At a shared boundary, that caret belongs to the preceding group
      // and may be a full line/paragraph gap above the requested next text.
      // Choose the mounted window that actually owns this source coordinate.
      for (final body in _bodies.values) {
        final state = body.currentState;
        if (state == null) continue;
        final window = state.widget.window;
        final end = window.blocks.last.end;
        if (window.start <= anchor.offset && anchor.offset < end) {
          final point = state.pointForAnchor(anchor);
          if (point != null) return point;
        }
      }
      // True chapter EOF has no half-open owner. Preserve its final caret;
      // non-EOF missing owners must load/rebase rather than use a neighbour.
      if (anchor.offset != widget.chapter.end) return null;
    }
    // Zero-text images retain their full document/resource/occurrence identity.
    for (final body in _bodies.values) {
      final point = body.currentState?.pointForAnchor(anchor);
      if (point != null) return point;
    }
    return null;
  }

  Future<void> _awaitPageGeometry(int epoch) async {
    final watch = Stopwatch()..start();
    // Resolving a neighbouring sliver changes its estimated pixel extent.
    // Controls stay busy until the actual source boxes have been laid out.
    do {
      WidgetsBinding.instance.scheduleFrame();
      await WidgetsBinding.instance.endOfFrame;
      if (!mounted || epoch != _pageLayoutEpoch || !_pageDataLoading) return;
      if (watch.elapsed > const Duration(seconds: 10)) {
        throw StateError('Neighbouring page content did not load');
      }
      await Future<void>.delayed(const Duration(milliseconds: 16));
    } while (mounted);
  }

  Future<void> _rebasePage(SourceAnchor anchor, int epoch) async {
    final ordinal = widget.chapter.start == widget.chapter.end
        ? widget.firstOrdinal
        : await widget.store.ordinalAt(widget.bookId, anchor.offset);
    if (!mounted || epoch != _pageLayoutEpoch) return;
    final old = _scroll;
    old.removeListener(_position);
    setState(() {
      _scroll = ScrollController()..addListener(_position);
      _center = GlobalKey();
      _scrollLayout++;
      _restoreEpoch++;
      _restoreScheduled = false;
      _restored = false;
      _adjusting = false;
      _origin = ((ordinal - widget.firstOrdinal) ~/ 2).clamp(0, _count - 1);
      _initialOffset = anchor.offset;
      _initialVisual = anchor.visual;
      _openingVisualRejected = false;
      _anchor = anchor;
      _geometry = null;
      _visible = const [];
      _pageClipHeight = null;
      _bodies.clear();
    });
    WidgetsBinding.instance.addPostFrameCallback((_) => old.dispose());
    final watch = Stopwatch()..start();
    while (mounted && epoch == _pageLayoutEpoch && !_restored) {
      await _awaitPageGeometry(epoch);
      if (watch.elapsed > const Duration(seconds: 10)) {
        throw StateError('Source page could not be restored');
      }
      if (!_restored) {
        await Future<void>.delayed(const Duration(milliseconds: 16));
      }
    }
  }

  Future<void> _turnPage(int direction) async {
    if (!mounted ||
        _pageWaiting ||
        !widget.active ||
        !_lifecycleActive ||
        _turningPage ||
        !_restored ||
        !_scroll.hasClients) {
      return;
    }
    final viewport = _viewport.currentContext?.findRenderObject();
    if (viewport is! RenderBox ||
        !viewport.hasSize ||
        viewport.size.height < 1) {
      return;
    }
    final rect = viewport.localToGlobal(Offset.zero) & viewport.size;
    final previousPixel = _scroll.offset, previousAnchor = _capture();
    final limit = direction > 0
        ? _scroll.position.maxScrollExtent
        : _scroll.position.minScrollExtent;
    if (direction > 0 && _sourceEndsIn(rect) ||
        (previousPixel - limit).abs() < .5) {
      if (direction > 0 ? widget.hasNextChapter : widget.hasPreviousChapter) {
        await widget.onChapterTurn?.call(direction);
      }
      return;
    }
    final epoch = _pageLayoutEpoch;
    setState(() {
      _turningPage = true;
      _pageClipHeight = null;
      _pageReadyReported = false;
    });
    _volume.update();
    _preserveOpeningOffset = false;
    _dwell.update(const [], active: false);
    widget.onReadingActive?.call(false);
    _selectionTimer?.cancel();
    _selectionRequest++;
    _ranges.clear();
    _chosen = null;
    _area.currentState?.selectableRegion.clearSelection();
    widget.onPageTurn?.call();
    try {
      await _awaitPageGeometry(epoch);
      if (!mounted || epoch != _pageLayoutEpoch || !_scroll.hasClients) return;
      SourceAnchor? destination;
      var target = _scroll.offset;
      final fromHistory = direction < 0 && _previousPages.isNotEmpty;
      if (direction > 0) {
        final next = _findNextPage(rect);
        destination = next?.anchor;
        target += next?.advance ?? rect.height;
      } else {
        destination = fromHistory
            ? _measureBoundary(
                'previous-history-anchor',
                rect,
                () => _previousPages.last,
              )
            : _measureBoundary(
                'previous-page-anchor',
                rect,
                () => _captureAt(rect.top - rect.height),
              );
        final point = destination == null
            ? null
            : _measureBoundary(
                'previous-anchor-point',
                rect,
                () => _pointForAnchor(destination!),
              );
        if (point == null) {
          if (destination == null) {
            throw StateError('Previous source page is not laid out');
          }
          await _rebasePage(destination, epoch);
          if (mounted && epoch == _pageLayoutEpoch && fromHistory) {
            _previousPages.removeLast();
          }
          return;
        }
        target += point.dy - (fromHistory ? destination!.globalY : rect.top);
      }
      target = target
          .clamp(
            _scroll.position.minScrollExtent,
            _scroll.position.maxScrollExtent,
          )
          .toDouble();
      if ((target - _scroll.offset).abs() < .5) return;
      if (widget.experience.pageAnimation == 'slide') {
        await _scroll.animateTo(
          target,
          duration: const Duration(milliseconds: 180),
          curve: Curves.easeOut,
        );
      } else {
        _scroll.jumpTo(target);
      }
      await _awaitPageGeometry(epoch);
      if (!mounted || epoch != _pageLayoutEpoch || !_scroll.hasClients) {
        return;
      }
      if (destination != null) {
        var point = _pointForAnchor(destination);
        if (point == null) {
          // A sliver crossing can discard its old extent and relocate a jump
          // to an unrelated source. Recreate only the bounded window around
          // the canonical destination, preserving the page history identities.
          await _rebasePage(destination, epoch);
          point = _pointForAnchor(destination);
        }
        if (point != null && mounted && epoch == _pageLayoutEpoch) {
          _scroll.jumpTo(
            (_scroll.offset +
                    point.dy -
                    (fromHistory ? destination.globalY : rect.top))
                .clamp(
                  _scroll.position.minScrollExtent,
                  _scroll.position.maxScrollExtent,
                ),
          );
          await _awaitPageGeometry(epoch);
        }
      }
      if (!mounted || epoch != _pageLayoutEpoch) return;
      if (direction > 0 && previousAnchor != null) {
        if (_previousPages.length >= 64) _previousPages.removeAt(0);
        _previousPages.add(previousAnchor);
      } else if (fromHistory) {
        _previousPages.removeLast();
      }
    } catch (_) {
      if (mounted) {
        widget.onError('翻页未完成，请稍后重试。');
      }
    } finally {
      if (mounted) {
        setState(() => _turningPage = false);
        _volume.update();
        _position();
      }
    }
  }

  Widget _pageControls() {
    final ready =
        _scroll.hasClients && _restored && !_turningPage && !_pageWaiting;
    final atStart =
        !ready ||
        (_scroll.offset - _scroll.position.minScrollExtent).abs() < .5;
    final viewport = _viewport.currentContext?.findRenderObject();
    final atEnd =
        !ready ||
        (_scroll.position.maxScrollExtent - _scroll.offset).abs() < .5 ||
        viewport is RenderBox &&
            viewport.hasSize &&
            _sourceEndsIn(viewport.localToGlobal(Offset.zero) & viewport.size);
    return ReaderFolio(
      children: [
        IconButton(
          key: const ValueKey('reader-page-prev'),
          tooltip: atStart && widget.hasPreviousChapter ? '上一章' : '上一页',
          onPressed: ready && (!atStart || widget.hasPreviousChapter)
              ? () => unawaited(_turnPage(-1))
              : null,
          icon: const Icon(Icons.chevron_left),
        ),
        Expanded(
          child: Text(
            widget.options.hideUnreadTitles
                ? '分页阅读'
                : '${widget.chapter.title} · 分页',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            textAlign: TextAlign.center,
          ),
        ),
        IconButton(
          key: const ValueKey('reader-page-next'),
          tooltip: atEnd && widget.hasNextChapter ? '下一章' : '下一页',
          onPressed: ready && (!atEnd || widget.hasNextChapter)
              ? () => unawaited(_turnPage(1))
              : null,
          icon: const Icon(Icons.chevron_right),
        ),
      ],
    );
  }

  Widget _pageGestures(Widget child) => GestureDetector(
    supportedDevices: const {
      PointerDeviceKind.touch,
      PointerDeviceKind.stylus,
      PointerDeviceKind.invertedStylus,
    },
    onHorizontalDragEnd: _paged && widget.experience.swipeToTurn
        ? (details) {
            if (_ranges.isEmpty &&
                !_hadSelectionOnPointerDown &&
                (details.primaryVelocity ?? 0).abs() > 100) {
              unawaited(_turnPage(details.primaryVelocity! < 0 ? 1 : -1));
            }
          }
        : null,
    child: GestureDetector(
      behavior: HitTestBehavior.translucent,
      onTapUp:
          widget.onCenterTap != null || _paged && widget.experience.tapToTurn
          ? (details) {
              if (_ranges.isNotEmpty || _hadSelectionOnPointerDown) {
                return;
              }
              final box = _viewport.currentContext?.findRenderObject();
              if (box is! RenderBox || !box.hasSize) {
                return;
              }
              final x =
                  box.globalToLocal(details.globalPosition).dx / box.size.width;
              if (x >= .3 && x <= .7) {
                widget.onCenterTap?.call();
              } else if (_paged && widget.experience.tapToTurn && x < .3) {
                _pageFocus.requestFocus();
                unawaited(_turnPage(-1));
              } else if (_paged && widget.experience.tapToTurn && x > .7) {
                _pageFocus.requestFocus();
                unawaited(_turnPage(1));
              }
            }
          : null,
      child: child,
    ),
  );

  void _layoutChanged() {
    if (_restoreScheduled) return;
    _restoreScheduled = true;
    final epoch = ++_restoreEpoch;
    // LayoutBuilder can already have a new ancestor origin while its children
    // still carry the previous layout. Use the last completed frame's anchor
    // and retain its viewport-relative position, never its old global screen Y.
    final stable = _restored ? _anchor ?? _capture() : null;
    final keepOpeningVisual =
        _preserveOpeningOffset &&
        !_openingVisualRejected &&
        _initialVisual != null;
    final anchor = keepOpeningVisual && _restored
        ? SourceAnchor(_initialOffset, 0, visual: _initialVisual)
        : stable;
    final relativeY = keepOpeningVisual
        ? 28.0
        : stable == null
        ? null
        : stable.globalY -
              (_anchorViewportTop ??
                  (_viewport.currentContext?.findRenderObject() as RenderBox?)
                      ?.localToGlobal(Offset.zero)
                      .dy ??
                  0);
    void restore(int attempt) {
      if (!mounted || epoch != _restoreEpoch || !_scroll.hasClients) return;
      if (!_restored && _bodies[_origin]?.currentState == null) {
        // A predecessor may finish its asynchronous query before the opening
        // group. Its end caret must not prematurely complete restoration.
        _restoreScheduled = false;
        return;
      }
      final offset = anchor?.offset ?? _initialOffset;
      var point = _pointForAnchor(
        SourceAnchor(
          offset,
          0,
          visual: anchor?.visual ?? (!_restored ? _initialVisual : null),
        ),
      );
      if (point == null && _bodies[_origin]?.currentState != null) {
        _openingVisualRejected = true;
        point = _pointForAnchor(SourceAnchor(offset, 0));
      }
      final viewport = _viewport.currentContext?.findRenderObject();
      if (point != null && viewport is RenderBox) {
        final visual = anchor?.visual ?? (!_restored ? _initialVisual : null);
        final top = viewport.localToGlobal(Offset.zero).dy;
        final desired = _paged && visual == null
            ? top
            : top + (relativeY ?? 28);
        final target = (_scroll.offset + point.dy - desired).clamp(
          _scroll.position.minScrollExtent,
          _scroll.position.maxScrollExtent,
        );
        if ((target - _scroll.offset).abs() > .5 && attempt < 3) {
          _adjusting = true;
          _scroll.jumpTo(target);
          // A jump changes the scroll position before RenderViewport applies
          // its new transform. Never record or restore from the old geometry.
          WidgetsBinding.instance.addPostFrameCallback(
            (_) => restore(attempt + 1),
          );
          WidgetsBinding.instance.scheduleFrame();
          return;
        }
        _adjusting = false;
        _restored = true;
        if (!_turningPage) _report();
      }
      _restoreScheduled = false;
    }

    WidgetsBinding.instance.addPostFrameCallback((_) => restore(0));
  }

  void _rejectSelection(String message) {
    if (_rejectingSelection) return;
    _rejectingSelection = true;
    ++_selectionRequest;
    _selectionTimer?.cancel();
    _ranges.clear();
    _chosen = null;
    widget.onSelectionRejected?.call(message);
    widget.onError(message);
    // The callback may originate in a selectable's dispatch. Clear after that
    // dispatch finishes, while the same selectable registry is still mounted.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _area.currentState?.selectableRegion.clearSelection();
      _rejectingSelection = false;
    });
    WidgetsBinding.instance.scheduleFrame();
  }

  void _partial(int group, SourceSelection? selection) {
    if (!mounted) return;
    if (_rejectingSelection) return;
    if (selection == null) {
      _ranges.remove(group);
    } else {
      _ranges[group] = selection;
    }
    final request = ++_selectionRequest;
    _selectionTimer?.cancel();
    _selectionTimer = Timer(const Duration(milliseconds: 16), () async {
      if (!mounted || _ranges.isEmpty) return;
      final from = _ranges.values.map((s) => s.start).reduce(math.min);
      final to = _ranges.values.map((s) => s.end).reduce(math.max);
      final range = SourceRange(from, to);
      if (_bodies.values.any(
        (key) => key.currentState?.crossesUnshownTableCells(range) ?? false,
      )) {
        _rejectSelection(EpubSurfaceState.tableSelectionWarning);
        return;
      }
      if (to - from > 32768) {
        _rejectSelection('每次选文最多 32768 个 UTF-16 单元，请缩短选区');
        return;
      }
      try {
        final source = await widget.store.selection(widget.bookId, from, to);
        if (!mounted || request != _selectionRequest) return;
        _chosen = source;
        widget.onSelection(source);
      } catch (error) {
        if (mounted && request == _selectionRequest) {
          _rejectSelection(error.toString());
        }
      }
    });
  }

  Future<void> _copy() async {
    if (_chosen != null) {
      await copyTextForUser(context, _chosen!.displayText);
    }
  }

  @override
  void didUpdateWidget(ContinuousReader oldWidget) {
    super.didUpdateWidget(oldWidget);
    _volume.update();
    if (oldWidget.experience.readingMode != widget.experience.readingMode) {
      _clearPageCache();
      _layoutChanged();
      if (_paged) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) {
            _pageFocus.requestFocus();
          }
        });
      }
    }
    if (widget.active != oldWidget.active) {
      if (!widget.active) {
        _pageWaiting = false;
      }
      _dwell.update(const [], active: false);
      _position();
    }
    if (oldWidget.fontSize != widget.fontSize ||
        oldWidget.layoutRevision != widget.layoutRevision ||
        oldWidget.options != widget.options ||
        oldWidget.highlight != widget.highlight && widget.highlight != null) {
      _clearPageCache();
      if (oldWidget.fontSize != widget.fontSize ||
          oldWidget.layoutRevision != widget.layoutRevision ||
          oldWidget.options != widget.options) {
        _preserveOpeningOffset = false;
      }
      _selectionRequest++;
      _selectionTimer?.cancel();
      _area.currentState?.selectableRegion.clearSelection();
      _ranges.clear();
      _dwell.update(const [], active: false);
      _layoutChanged();
    }
  }

  Widget _group(int group) => _ReadingGroup(
    key: ValueKey(group),
    store: widget.store,
    bookId: widget.bookId,
    ordinal: widget.firstOrdinal + group * 2,
    chapter: widget.chapter,
    fontSize: widget.fontSize,
    options: widget.options,
    highlight: widget.highlight,
    marksRevision: widget.marksRevision,
    focusOffset: _anchor?.offset ?? widget.targetOffset,
    onError: (error) {
      if (_pageWaiting && mounted) {
        setState(() => _pageWaiting = false);
      }
      widget.onError(error);
    },
    onLink: widget.onLink,
    register: (key) => _bodies[group] = key,
    unregister: (key) {
      if (identical(_bodies[group], key)) {
        _bodies.remove(group);
        _ranges.remove(group);
      }
    },
    beforeLayout: () {
      // Slivers preserve the scroll geometry around their center while an
      // adjacent item resolves. Re-anchoring every batch would undo a user's
      // scroll just as the next item loads.
      if (!_restored ||
          _preserveOpeningOffset &&
              !_openingVisualRejected &&
              _initialVisual != null) {
        _layoutChanged();
      }
      _position();
    },
    onSelection: (s) => _partial(group, s),
    onSelectionRejected: _rejectSelection,
  );

  Widget _scrollBody() => Actions(
    actions: {
      CopySelectionTextIntent: CallbackAction<CopySelectionTextIntent>(
        onInvoke: (_) {
          unawaited(_copy());
          return null;
        },
      ),
    },
    child: SelectionArea(
      key: _area,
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
      // Descend below SelectableRegion so its touch horizontal-selection
      // recognizer cannot win every swipe. Long press still selects; mouse
      // dragging remains owned by SelectableRegion.
      child: _pageGestures(
        Listener(
          onPointerDown: (event) {
            _pointerHeld = true;
            _hadSelectionOnPointerDown = _ranges.isNotEmpty;
            _volume.update();
            widget.onReadingActive?.call(false);
            if (event.buttons == 1 && !_hadSelectionOnPointerDown) {
              _ranges.clear();
              _selectionRequest++;
            }
          },
          onPointerUp: (_) {
            _pointerHeld = false;
            _volume.update();
            _position();
          },
          onPointerCancel: (_) {
            _pointerHeld = false;
            _volume.update();
            _position();
          },
          child: KeyedSubtree(
            key: _viewport,
            child: ClipRect(
              clipper: _PageClip(_paged ? _pageClipHeight : null),
              child: NotificationListener<ScrollNotification>(
                onNotification: (notification) {
                  if (notification is ScrollStartNotification) {
                    if (_restored &&
                        !_adjusting &&
                        !_restoreScheduled &&
                        !notification.metrics.outOfRange) {
                      _preserveOpeningOffset = false;
                    }
                    widget.onReadingActive?.call(false);
                    _dwell.update(const [], active: false);
                  }
                  if (notification is ScrollEndNotification) _position();
                  return false;
                },
                child: Scrollbar(
                  controller: _scroll,
                  child: LayoutBuilder(
                    builder: (context, constraints) {
                      final size = Size(
                        constraints.maxWidth,
                        constraints.maxHeight,
                      );
                      if (_viewportSize != null &&
                          _viewportSize != size &&
                          _restored &&
                          (_paged || _anchor?.visual != null)) {
                        // Capture the image before the new constraints resize its
                        // box. Loading an adjacent text batch remains untouched.
                        _layoutChanged();
                        _clearPageCache();
                      }
                      _viewportSize = size;
                      _position();
                      return KeyedSubtree(
                        key: ValueKey(_scrollLayout),
                        child: CustomScrollView(
                          key: const ValueKey('chapter-scroll'),
                          controller: _scroll,
                          physics: _paged
                              ? const NeverScrollableScrollPhysics()
                              : null,
                          center: _center,
                          scrollCacheExtent: ScrollCacheExtent.pixels(
                            _paged
                                ? math.max(350.0, constraints.maxHeight + 128)
                                : 350,
                          ),
                          slivers: [
                            SliverList(
                              delegate: SliverChildBuilderDelegate(
                                (context, i) => _group(_origin - i - 1),
                                childCount: _origin,
                              ),
                            ),
                            SliverList(
                              key: _center,
                              delegate: SliverChildBuilderDelegate(
                                (context, i) => _group(_origin + i),
                                childCount: _count - _origin,
                              ),
                            ),
                            const SliverToBoxAdapter(
                              child: SelectionContainer.disabled(
                                child: Padding(
                                  padding: EdgeInsets.symmetric(vertical: 28),
                                  child: Center(child: Text('本章结束')),
                                ),
                              ),
                            ),
                          ],
                        ),
                      );
                    },
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    ),
  );

  @override
  Widget build(BuildContext context) => ReadingCanvas(
    options: widget.options,
    child: Column(
      children: [
        Expanded(
          child: Focus(
            focusNode: _pageFocus,
            autofocus: _paged,
            skipTraversal: !_paged,
            child: _scrollBody(),
          ),
        ),
        if (_paged && !widget.experience.chromeHidden) _pageControls(),
      ],
    ),
  );

  @override
  void dispose() {
    _volume.dispose();
    FocusManager.instance.removeEarlyKeyEventHandler(_pageKey);
    _pageFocus.dispose();
    WidgetsBinding.instance.removeObserver(this);
    _selectionRequest++;
    _selectionTimer?.cancel();
    _dwell.dispose();
    _scroll.removeListener(_position);
    _scroll.dispose();
    super.dispose();
  }
}

class _PageClip extends CustomClipper<Rect> {
  const _PageClip(this.height);
  final double? height;
  @override
  Rect getClip(Size size) => Rect.fromLTWH(
    0,
    0,
    size.width,
    math.min(size.height, math.max(0.0, height ?? size.height)),
  );
  @override
  bool shouldReclip(_PageClip oldClipper) => oldClipper.height != height;
}

class _ReadingGroup extends StatefulWidget {
  const _ReadingGroup({
    super.key,
    required this.store,
    required this.bookId,
    required this.ordinal,
    required this.chapter,
    required this.fontSize,
    required this.options,
    required this.highlight,
    required this.marksRevision,
    required this.focusOffset,
    required this.onError,
    required this.register,
    required this.unregister,
    required this.beforeLayout,
    required this.onSelection,
    required this.onSelectionRejected,
    this.onLink,
  });
  final ReaderStore store;
  final int bookId, ordinal;
  final ChapterEntry chapter;
  final double fontSize;
  final ReadingOptions options;
  final SourceSelection? highlight;
  final int marksRevision;
  final int focusOffset;
  final ValueChanged<String> onError;
  final ValueChanged<EpubLinkSpan>? onLink;
  final ValueChanged<GlobalKey<EpubSurfaceState>> register, unregister;
  final VoidCallback beforeLayout;
  final ValueChanged<SourceSelection?> onSelection;
  final ValueChanged<String> onSelectionRejected;
  @override
  State<_ReadingGroup> createState() => _ReadingGroupState();
}

class _ReadingGroupState extends State<_ReadingGroup>
    with AutomaticKeepAliveClientMixin {
  final _key = GlobalKey<EpubSurfaceState>();
  ReadingWindow? _window;
  String? _error;
  bool _selected = false;
  int _marksRequest = 0;
  List<SourceRange> _savedHighlights = const [];
  @override
  bool get wantKeepAlive => _selected;
  @override
  void initState() {
    super.initState();
    widget.register(_key);
    unawaited(_load());
  }

  Future<void> _load() async {
    try {
      final window = await widget.store.chapterWindow(
        widget.bookId,
        widget.ordinal,
        widget.chapter,
      );
      if (!mounted) return;
      widget.beforeLayout();
      setState(() => _window = window);
      unawaited(_loadHighlights());
    } catch (error) {
      if (mounted) setState(() => _error = error.toString());
    }
  }

  @override
  void didUpdateWidget(_ReadingGroup oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.marksRevision != widget.marksRevision) {
      unawaited(_loadHighlights());
    }
  }

  Future<void> _loadHighlights() async {
    final request = ++_marksRequest, window = _window;
    if (window == null || window.text.isEmpty) return;
    try {
      final ranges = await widget.store.savedHighlightRanges(
        widget.bookId,
        window.start,
        window.start + window.text.length,
      );
      if (!mounted || request != _marksRequest || _window != window) return;
      // Colour-only refresh: do not clear selection, restore the scroll anchor
      // or restart the two-second dwell timer when a mark finishes loading.
      setState(() => _savedHighlights = ranges);
    } catch (error) {
      if (mounted && request == _marksRequest) {
        widget.onError('划线加载失败：$error');
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    if (_error != null) {
      return Padding(
        padding: const EdgeInsets.all(24),
        child: Text('正文加载失败：$_error'),
      );
    }
    if (_window == null) {
      return const SizedBox(
        height: 200,
        child: Center(child: CircularProgressIndicator()),
      );
    }
    return NotificationListener<SizeChangedLayoutNotification>(
      onNotification: (_) {
        widget.beforeLayout();
        return false;
      },
      child: SizeChangedLayoutNotifier(
        child: EpubSurface(
          key: _key,
          window: _window!,
          fontSize: widget.fontSize,
          options: widget.options,
          highlight: widget.highlight,
          savedHighlights: _savedHighlights,
          initialOffset: widget.focusOffset,
          embedded: true,
          onSelection: (_) {},
          onSelectionRejected: widget.onSelectionRejected,
          onLink: widget.onLink,
          onPartialSelection: (selection) {
            if (_selected != (selection != null)) {
              _selected = selection != null;
              updateKeepAlive();
            }
            widget.onSelection(selection);
          },
        ),
      ),
    );
  }

  @override
  void dispose() {
    _marksRequest++;
    widget.unregister(_key);
    super.dispose();
  }
}
