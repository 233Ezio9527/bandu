import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';

import 'reader_stationery.dart';

import 'package:flutter/services.dart';
import 'package:pdfrx/pdfrx.dart';

import '../core/pdf_text.dart';
import '../core/pdf_text_geometry.dart';
import '../core/pdf_view_mapping.dart';
import '../core/pdf_viewport.dart';
import '../core/read_scope.dart';
import '../core/text_blocks.dart';
import '../data/pdf_engine_input.dart';
import '../data/pdf_index_job.dart';
import '../data/pdf_options.dart';
import '../data/highlight_ranges.dart';
import '../data/reader_store.dart';
import 'pdf_document_session.dart';

final _pdfClosures = <Future<void>>{};

/// Await native reads and index commits before deleting source files or SQLite.
Future<void> waitForPdfSurfaces() async {
  while (_pdfClosures.isNotEmpty) {
    await Future.wait(List.of(_pdfClosures));
  }
}

/// The screen owns one document; the full index rotates a separate bounded
/// native document. Cache budgets do not cap total PDFium/process memory.
class PdfSurface extends StatefulWidget {
  const PdfSurface({
    super.key,
    required this.path,
    this.store,
    this.bookId,
    this.initialPage = 0,
    this.initialPosition,
    this.options = const PdfReadingOptions(),
    this.onAnchor,
    this.marksRevision = 0,
    this.navigationHighlight,
    this.active = true,
    this.indexActive = true,
    this.onSelection,
    this.onVisible,
    this.onRead,
    this.onPosition,
    this.onPage,
    this.onJump,
    this.onIndex,
    this.onError,
    this.onReadingActive,
    this.occlusions,
  });
  final String path;
  final ReaderStore? store;
  final int? bookId;
  final int initialPage;
  final PdfPosition? initialPosition;
  final PdfReadingOptions options;
  final ValueChanged<PdfPosition>? onAnchor;
  final int marksRevision;
  final SourceSelection? navigationHighlight;
  final bool active;
  final bool indexActive;
  final ValueChanged<SourceSelection?>? onSelection;
  final ValueChanged<List<SourceRange>>? onVisible, onRead;
  final ValueChanged<int>? onPosition, onPage;
  final VoidCallback? onJump;
  final ValueChanged<PdfIndexState>? onIndex;
  final ValueChanged<String>? onError;
  final ValueChanged<bool>? onReadingActive;
  final List<Rect> Function()? occlusions;
  @override
  PdfSurfaceState createState() => PdfSurfaceState();
}

class PdfSurfaceState extends State<PdfSurface> {
  PdfViewerController controller = PdfViewerController();
  final _viewport = GlobalKey();
  final _keyboardFocus = FocusNode(debugLabel: 'PDF reader');
  late PdfDocumentSession _session = PdfDocumentSession(
    widget.path,
    singlePage: widget.options.mode == 'paged'
        ? (widget.initialPosition?.page ?? widget.initialPage)
        : null,
  );
  Future<void> _navigation = Future.value();
  Completer<void>? _viewerMounted;
  late PdfPosition? _pendingAnchor = widget.initialPosition;
  late bool _followsFit = widget.initialPosition?.zoomRatio == null;
  int _restoring = 0;
  bool _resizing = false;
  double? _appliedZoom;
  Size? _lastSize;
  PdfPosition? _lastAnchor;
  int _resizeEpoch = 0;
  bool get followsFit => _followsFit;
  PdfDocumentSession? _preparing;
  StreamSubscription<PdfDocumentEvent>? _documentEvents;
  final _measuredPages = <int>{};
  final _readyImages = <int>{};
  Map<int, List<PdfRect>> _highlightRects = {};
  Map<int, List<PdfRect>> _navigationHighlightRects = {};
  int get paintedNavigationHighlightRectCount => _navigationHighlightRects
      .values
      .fold(0, (sum, list) => sum + list.length);
  int get paintedHighlightRectCount =>
      _highlightRects.values.fold(0, (sum, list) => sum + list.length);
  Timer? _recycleTimer;
  Future<void>? _recycling;
  int _recycles = 0;
  int get nativeDocumentRecycles => _recycles;
  int get measuredNativePages => _measuredPages.length;
  (int, double, double, double)? _restoreViewport;
  late final StableReadTracker _dwell = StableReadTracker((r) {
    if (mounted && widget.active && !_pointerDown) widget.onRead?.call(r);
  });
  PdfDocument? get _document => _session.document;
  PdfIndexState? _index;
  PdfIndexJob? _job;
  Future<void>? _indexing;
  int _epoch = 0, _selectionEpoch = 0, _pages = 0, _page = 0;
  int _jumpEpoch = 0;
  bool _reporting = false, _again = false, _scheduled = false;
  bool _pointerDown = false, _ready = false, _initializedIndex = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _page = widget.initialPosition?.page ?? widget.initialPage;
    controller.addListener(_changed);
    unawaited(
      _session.ready.then<void>(
        (_) {},
        onError: (Object error, StackTrace _) => _failed(error),
      ),
    );
  }

  Future<T> _request<T>(Future<T> Function() action) => _session.read(action);

  PdfPosition? get currentPosition {
    if (!_ready || !controller.isReady) return null;
    final visible = _visiblePages(controller.visibleRect);
    if (visible.isEmpty) return null;
    final current = controller.pageNumber;
    final candidate = current == null ? null : current - 1;
    final index = candidate != null && visible.contains(candidate)
        ? candidate
        : visible.first;
    final rect = controller.layout.pageLayouts[index];
    final viewport = controller.visibleRect;
    return PdfPosition(
      _session.mapping.sourceIndex(index),
      fraction: (viewport.top - rect.top) / rect.height,
      xFraction: (viewport.left - rect.left) / rect.width,
      zoomRatio: _followsFit
          ? null
          : controller.currentZoom * rect.width / controller.viewSize.width,
    );
  }

  Future<void> _restoreAnchor(PdfPosition position) async {
    if (!mounted) return;
    final owner = _session, viewController = controller;
    _restoring++;
    try {
      await owner.read(() async {
        final index = owner.mapping.viewIndex(
          position.page.clamp(0, _pages - 1),
        );
        if (index == null) return;
        final doc = owner.document!;
        if (!doc.pages[index].isLoaded) {
          await doc.loadPagesProgressively<void>(
            startPageNumber: index + 1,
            loadUnitDuration: Duration.zero,
            onPageLoadProgress: (_, total, data) => !doc.pages[index].isLoaded,
          );
        }
        if (!mounted ||
            !identical(owner, _session) ||
            !viewController.isReady) {
          return;
        }
        // Progressive loading publishes real page dimensions before the
        // viewer has laid them out. Placing an anchor in that old estimated
        // rectangle changes both its relative zoom and pan on the next frame.
        // Wait for the target's actual geometry before deriving its transform.
        while ((viewController.layout.pageLayouts[index].width -
                        doc.pages[index].width)
                    .abs() >
                0.000001 ||
            (viewController.layout.pageLayouts[index].height -
                        doc.pages[index].height)
                    .abs() >
                0.000001) {
          viewController.invalidate();
          WidgetsBinding.instance.ensureVisualUpdate();
          await WidgetsBinding.instance.endOfFrame;
          if (!mounted ||
              !identical(owner, _session) ||
              !viewController.isReady) {
            return;
          }
        }
        if (viewController.viewSize.shortestSide <= 16) return;
        final placement = placePdfViewport(
          page: viewController.layout.pageLayouts[index],
          viewport: viewController.viewSize,
          position: position,
          fit: widget.options.fit,
          singlePage: owner.singlePage != null,
        );
        await viewController.goToPosition(
          documentOffset: placement.offset,
          zoom: placement.zoom,
        );
        if (mounted && identical(owner, _session) && viewController.isReady) {
          _appliedZoom = viewController.currentZoom;
          _lastAnchor = currentPosition;
        }
      });
    } finally {
      _restoring--;
    }
  }

  void _trackViewportSize(Size size) {
    final previous = _lastSize;
    _lastSize = size;
    if (previous == null || previous == size || !_ready) return;
    final anchor = _lastAnchor ?? currentPosition;
    if (anchor == null) return;
    final epoch = ++_resizeEpoch;
    _resizing = true;
    _epoch++;
    _dwell.update(const [], active: false);
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted || epoch != _resizeEpoch) return;
      try {
        if (_ready && controller.isReady) await _restoreAnchor(anchor);
      } catch (error) {
        _failed(error);
      } finally {
        if (mounted && epoch == _resizeEpoch) {
          _resizing = false;
          _changed();
        }
      }
    });
  }

  Future<void> resetFit() async {
    if (!_ready || !controller.isReady) return;
    _followsFit = true;
    await _restoreAnchor(PdfPosition(_page));
    _changed();
  }

  void _retainKeyboardFocus(bool wanted) {
    if (!mounted || !wanted) return;
    final current = FocusManager.instance.primaryFocus;
    if (current == null ||
        current is FocusScopeNode ||
        identical(current, _keyboardFocus)) {
      _keyboardFocus.requestFocus();
    }
  }

  Future<bool> _navigate(
    PdfPosition position,
    PdfReadingOptions options, {
    bool Function()? permitted,
  }) {
    final task = _navigation.then((_) async {
      if (!mounted || permitted?.call() == false) return false;
      await _recycling;
      if (!mounted || permitted?.call() == false) return false;
      final old = _session;
      final fresh = PdfDocumentSession(
        widget.path,
        singlePage: options.mode == 'paged' ? position.page : null,
      );
      _preparing = fresh;
      var adopted = false;
      try {
        await fresh.ready;
        if (!mounted || permitted?.call() == false) return false;
        await old.idle;
        if (!mounted || permitted?.call() == false) return false;
        // Do not detach the live viewer's listeners while a cancellable fresh
        // document is merely being prepared. The adoption below is synchronous.
        final oldEvents = _documentEvents;
        _documentEvents = null;
        final keepFocus = _keyboardFocus.hasFocus;
        controller.removeListener(_changed);
        _selectionEpoch++;
        widget.onSelection?.call(null);
        final ready = Completer<void>();
        setState(() {
          _session = fresh;
          controller = PdfViewerController()..addListener(_changed);
          _page = position.page.clamp(0, fresh.mapping.sourceCount - 1);
          _pendingAnchor = position;
          _followsFit = position.zoomRatio == null;
          _appliedZoom = null;
          _lastAnchor = position;
          _restoreViewport = null;
          _ready = false;
          _readyImages.clear();
          _highlightRects.clear();
          _navigationHighlightRects.clear();
          _measuredPages.clear();
          _viewerMounted = ready;
        });
        adopted = true;
        _changed();
        await oldEvents?.cancel();
        await WidgetsBinding.instance.endOfFrame;
        await old.close();
        await ready.future;
        if (!mounted || permitted?.call() == false) return false;
        _retainKeyboardFocus(keepFocus);
        return _ready && currentPosition != null;
      } finally {
        if (identical(_preparing, fresh)) _preparing = null;
        if (!adopted) await fresh.close();
      }
    });
    final settled = task.catchError((Object error) {
      _failed(error);
      return false;
    });
    _navigation = settled.then<void>((_) {});
    return settled;
  }

  void _failed(Object error) {
    if (_viewerMounted?.isCompleted == false) _viewerMounted!.complete();
    if (!mounted) return;
    setState(() => _error = '$error');
    widget.onError?.call('$error');
  }

  void _changed() {
    if (!mounted) return;
    if (_ready && controller.isReady && _restoring == 0 && !_resizing) {
      final zoom = controller.currentZoom;
      if (_appliedZoom != null && (zoom - _appliedZoom!).abs() > .0001) {
        _followsFit = false;
      }
      _lastAnchor = currentPosition;
    }
    _epoch++;
    _dwell.update(const [], active: false);
    widget.onReadingActive?.call(false);
    // A discussion/search route uses the last actual viewport as its scope,
    // like the text reader. Suspension stops timers and work, not provenance.
    if (!widget.active) return;
    widget.onVisible?.call(const []);
    _scheduleRecycle();
    _reportLater();
  }

  void _reportLater() {
    if (_scheduled || !mounted) return;
    _scheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _scheduled = false;
      if (mounted) unawaited(_report());
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  Future<void> _viewerReady(PdfDocument doc) async {
    if (!mounted || doc != _document) return;
    setState(() {
      _ready = true;
      _pages = _session.mapping.sourceCount;
    });
    _measuredPages.clear();
    for (final page in doc.pages) {
      if (page.isLoaded) _measuredPages.add(page.pageNumber);
    }
    await _documentEvents?.cancel();
    if (!mounted || doc != _document) return;
    _documentEvents = doc.events.listen((event) {
      if (!mounted || doc != _document) return;
      if (event is PdfDocumentPageStatusChangedEvent) {
        for (final entry in event.changes.entries) {
          if (entry.value.page.isLoaded) _measuredPages.add(entry.key);
        }
        _scheduleRecycle();
      }
    });
    final restore = _restoreViewport;
    _restoreViewport = null;
    if (restore != null && controller.isReady) {
      _restoring++;
      try {
        final rect = controller.layout.pageLayouts[restore.$1];
        await controller.goToPosition(
          documentOffset: Offset(
            rect.left + rect.width * restore.$3,
            rect.top + rect.height * restore.$2,
          ),
          zoom: restore.$4 * controller.viewSize.width / rect.width,
        );
        _appliedZoom = controller.currentZoom;
        _lastAnchor = currentPosition;
      } finally {
        _restoring--;
      }
    } else if (controller.isReady) {
      await _restoreAnchor(_pendingAnchor ?? PdfPosition(_page));
      _pendingAnchor = null;
    }
    if (_viewerMounted?.isCompleted == false) _viewerMounted!.complete();
    final store = widget.store, id = widget.bookId;
    if (!_initializedIndex && store != null && id != null) {
      _initializedIndex = true;
      try {
        final previous = await store.pdfIndexState(id);
        if (!mounted) return;
        if (previous == null) {
          _startIndex();
        } else {
          if (['pending', 'running'].contains(previous.status)) {
            await store.pausePdfIndex(id);
          }
          if (!mounted) return;
          _indexed((await store.pdfIndexState(id))!);
        }
      } catch (error) {
        _failed(error);
      }
    }
    _reportLater();
  }

  void _indexed(PdfIndexState value) {
    if (!mounted) return;
    setState(() => _index = value);
    widget.onIndex?.call(value);
    _reportLater();
  }

  void _startIndex() {
    final doc = _session.sourceDocument,
        store = widget.store,
        id = widget.bookId;
    if (!mounted ||
        !widget.indexActive ||
        doc == null ||
        store == null ||
        id == null ||
        _job != null) {
      return;
    }
    final job = PdfIndexJob(store);
    if (doc.pages.isEmpty || doc.pages.length > 100000) {
      _failed(StateError('本地文字索引支持 1–100000 页，当前 PDF 仍可阅读'));
      return;
    }
    final input = PdfBatchedIndexInput(widget.path, doc.pages.length);
    setState(() {
      _job = job;
      _error = null;
    });
    _indexing = job
        .run(id, widget.path, input, onProgress: _indexed)
        .then<void>(_indexed)
        .catchError((Object error) => _failed(error))
        .whenComplete(() async {
          await input.close();
          if (mounted) setState(() => _job = null);
        });
  }

  List<int> _visiblePages(Rect viewport) {
    final pages = controller.layout.pageLayouts;
    // Binary search the default vertical layout rather than walking the book.
    var lo = 0, hi = pages.length;
    while (lo < hi) {
      final mid = (lo + hi) ~/ 2;
      if (pages[mid].bottom <= viewport.top) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    final result = <int>[];
    for (var i = lo; i < pages.length && result.length < 128; i++) {
      if (pages[i].top >= viewport.bottom) break;
      if (pages[i].overlaps(viewport)) result.add(i);
    }
    return result;
  }

  void _scheduleRecycle() {
    _recycleTimer?.cancel();
    if (!mounted ||
        _session.singlePage != null ||
        _measuredPages.length < 64 ||
        _recycling != null ||
        !widget.active) {
      return;
    }
    _recycleTimer = Timer(const Duration(milliseconds: 900), () {
      if (!mounted ||
          !_ready ||
          _measuredPages.length < 64 ||
          !controller.isReady ||
          _pointerDown ||
          !widget.active ||
          controller.textSelectionDelegate.hasSelectedText) {
        return;
      }
      _recycling = _recycle().whenComplete(() {
        _recycling = null;
        _scheduleRecycle();
      });
    });
  }

  Future<void> _recycle() async {
    final old = _session, oldController = controller;
    final keepFocus = _keyboardFocus.hasFocus;
    final epoch = _epoch;
    final visible = _visiblePages(controller.visibleRect);
    if (visible.isEmpty) return;
    final page = visible.first;
    final rect = controller.layout.pageLayouts[page],
        viewport = controller.visibleRect;
    final anchor = (
      page,
      (viewport.top - rect.top) / rect.height,
      (viewport.left - rect.left) / rect.width,
      controller.currentZoom * rect.width / controller.viewSize.width,
    );
    final fresh = PdfDocumentSession(widget.path);
    _preparing = fresh;
    var adopted = false;
    try {
      final document = await fresh.ready;
      if (!mounted || !widget.active || epoch != _epoch) return;
      if (document.pages.length != _pages) throw StateError('PDF 页数发生变化');
      await fresh.read(() async {
        if (!document.pages[page].isLoaded) {
          await document.loadPagesProgressively<void>(
            startPageNumber: page + 1,
            loadUnitDuration: Duration.zero,
            onPageLoadProgress: (_, total, data) =>
                !document.pages[page].isLoaded,
          );
        }
      });
      await old.idle;
      if (!mounted ||
          !widget.active ||
          epoch != _epoch ||
          _pointerDown ||
          oldController.textSelectionDelegate.hasSelectedText) {
        return;
      }
      await _documentEvents?.cancel();
      if (!mounted || epoch != _epoch) return;
      oldController.removeListener(_changed);
      setState(() {
        _session = fresh;
        controller = PdfViewerController()..addListener(_changed);
        _restoreViewport = anchor;
        _appliedZoom = null;
        _ready = false;
        _readyImages.clear();
        _highlightRects.clear();
        _recycles++;
      });
      adopted = true;
      _changed();
      // The old viewer disposes its bitmap cache in this frame; then release
      // its native document after pending reads/render commands have finished.
      await WidgetsBinding.instance.endOfFrame;
      await old.close();
      _retainKeyboardFocus(keepFocus);
    } catch (error) {
      _failed(error);
    } finally {
      if (identical(_preparing, fresh)) _preparing = null;
      if (!adopted) await fresh.close();
    }
  }

  Future<void> _report() async {
    if (_reporting) {
      _again = true;
      return;
    }
    final store = widget.store, id = widget.bookId;
    if (!_ready ||
        _resizing ||
        _restoring > 0 ||
        !controller.isReady ||
        !widget.active ||
        _pointerDown ||
        store == null ||
        id == null) {
      return;
    }
    _reporting = true;
    final epoch = _epoch;
    try {
      await _request(() async {
        final viewport = controller.visibleRect;
        final box = _viewport.currentContext?.findRenderObject();
        if (box is! RenderBox || !box.hasSize) return;
        final occlusions = <Rect>[];
        for (final global in widget.occlusions?.call() ?? <Rect>[]) {
          final local = Rect.fromPoints(
            box.globalToLocal(global.topLeft),
            box.globalToLocal(global.bottomRight),
          );
          final converted = controller.textSelectionDelegate.doc2local
              .rectToDocument(_viewport.currentContext!, local);
          if (converted != null) occlusions.add(converted);
        }
        final ranges = <SourceRange>[];
        final highlights = <int, List<PdfRect>>{};
        final navigationHighlights = <int, List<PdfRect>>{};
        for (final ordinal in _visiblePages(viewport)) {
          if (!controller.hasPagePreview(ordinal + 1)) continue;
          final indexed = await store.pdfPage(
            id,
            _session.mapping.sourceIndex(ordinal),
          );
          if (!mounted || epoch != _epoch) return;
          if (indexed == null || !indexed.hasText) continue;
          final text = await controller.loadPageText(ordinal + 1);
          if (!mounted || epoch != _epoch) return;
          if (text == null || pdfTextHash(text.fullText) != indexed.hash) {
            continue;
          }
          final page = _document!.pages[ordinal],
              pageRect = controller.layout.pageLayouts[ordinal];
          final saved = await store.savedHighlightRanges(
            id,
            indexed.start,
            indexed.end,
          );
          if (!mounted || epoch != _epoch) return;
          highlights[ordinal] = [
            for (final range in saved)
              for (final fragment in PdfPageTextRange(
                pageText: text,
                start: range.start - indexed.start,
                end: range.end - indexed.start,
              ).enumerateFragmentBoundingRects())
                fragment.bounds,
          ];
          final navigation = widget.navigationHighlight;
          if (navigation != null &&
              navigation.bookId == id &&
              navigation.start < indexed.end &&
              navigation.end > indexed.start) {
            navigationHighlights[ordinal] = [
              for (final fragment in PdfPageTextRange(
                pageText: text,
                start: (navigation.start - indexed.start).clamp(
                  0,
                  text.fullText.length,
                ),
                end: (navigation.end - indexed.start).clamp(
                  0,
                  text.fullText.length,
                ),
              ).enumerateFragmentBoundingRects())
                fragment.bounds,
            ];
          }
          ranges.addAll(
            visiblePdfTextRanges(
              text: text.fullText,
              start: indexed.start,
              boxes: [
                for (final r in text.charRects)
                  r.toRectInDocument(page: page, pageRect: pageRect),
              ],
              viewport: viewport,
              occlusions: occlusions,
            ),
          );
        }
        if (!mounted || epoch != _epoch || !widget.active || _pointerDown) {
          return;
        }
        final visible = mergeRanges(ranges);
        _highlightRects = highlights;
        _navigationHighlightRects = navigationHighlights;
        controller.invalidate();
        widget.onVisible?.call(visible);
        if (visible.isNotEmpty) widget.onPosition?.call(visible.first.start);
        widget.onReadingActive?.call(true);
        final anchor = currentPosition;
        if (anchor != null) widget.onAnchor?.call(anchor);
        _dwell.update(visible);
      });
    } catch (error) {
      _failed(error);
    } finally {
      _reporting = false;
      if (_again) {
        _again = false;
        _reportLater();
      }
    }
  }

  Future<SourceSelection?> captureSelection(
    PdfTextSelection selection,
  ) => _request(() async {
    final store = widget.store, id = widget.bookId;
    if (store == null ||
        id == null ||
        !selection.hasSelectedText ||
        !selection.isCopyAllowed) {
      return null;
    }
    final points = selection.textSelectionPointRange;
    if (points == null) return null;
    final a = _session.mapping.sourceIndex(points.start.text.pageNumber - 1),
        z = _session.mapping.sourceIndex(points.end.text.pageNumber - 1);
    if (selection.isSelectingAllText || z - a > 127) {
      throw StateError('请选取较短的内容，每次最多跨 128 页');
    }
    final first = await store.pdfPage(id, a), last = await store.pdfPage(id, z);
    if (first == null || last == null) {
      throw StateError('所选页面尚未建立文字索引，请先继续本地索引');
    }
    pdfSelectionEnvelope(first, last, points.start.index, points.end.index);
    final ranges = await selection.getSelectedTextRanges();
    int? start, end;
    for (final range in ranges) {
      final indexed = await store.pdfPage(
        id,
        _session.mapping.sourceIndex(range.pageNumber - 1),
      );
      if (indexed == null ||
          pdfTextHash(range.pageText.fullText) != indexed.hash) {
        throw StateError('PDF 文字与索引不一致，未建立引用');
      }
      if (range.end <= range.start) continue;
      final aligned = alignPdfTextSelection(
        range.pageText.fullText,
        range.start,
        range.end,
      );
      start ??= indexed.start + aligned.start;
      end = indexed.start + aligned.end;
    }
    return start != null && end != null && end > start
        ? store.selection(id, start, end)
        : null;
  });

  void _selectionChanged(PdfTextSelection selection) {
    if (!mounted ||
        !controller.isReady ||
        !identical(selection, controller.textSelectionDelegate)) {
      return;
    }
    _scheduleRecycle();
    final epoch = ++_selectionEpoch;
    unawaited(
      captureSelection(selection)
          .then((source) {
            if (mounted && epoch == _selectionEpoch) {
              widget.onSelection?.call(source);
            }
          })
          .catchError((Object error) {
            if (!mounted || epoch != _selectionEpoch || !controller.isReady) {
              return;
            }
            widget.onSelection?.call(null);
            unawaited(controller.textSelectionDelegate.clearTextSelection());
            _failed(error);
          }),
    );
  }

  Future<void> _copySelection() async {
    try {
      final source = await captureSelection(controller.textSelectionDelegate);
      if (source != null && mounted) {
        // PDF filters affect AI only. Copy the same original text as displayed.
        await Clipboard.setData(ClipboardData(text: source.text));
      }
    } catch (error) {
      _failed(error);
    }
  }

  Future<void> goToPage(int ordinal) async {
    _jumpEpoch++;
    await _goToPage(ordinal);
  }

  Future<bool> _goToPage(int ordinal, {bool Function()? permitted}) async {
    if (!_ready || !controller.isReady || ordinal < 0 || ordinal >= _pages) {
      return false;
    }
    if (permitted?.call() == false) return false;
    if (ordinal != _page) widget.onJump?.call();
    if (_session.singlePage != null) {
      return _navigate(
        PdfPosition(ordinal),
        widget.options,
        permitted: permitted,
      );
    }
    _changed();
    await controller.goToPage(pageNumber: ordinal + 1, duration: Duration.zero);
    if (!mounted || permitted?.call() == false) return false;
    _reportLater();
    return true;
  }

  Future<bool> goToAnchor(
    PdfPosition position, {
    bool Function()? permitted,
  }) async {
    final jump = ++_jumpEpoch;
    bool current() => jump == _jumpEpoch && permitted?.call() != false;
    if (!_ready || !position.validFor(_pages) || !current()) {
      return false;
    }
    widget.onJump?.call();
    return _navigate(position, widget.options, permitted: current);
  }

  Future<bool> goToSource(
    SourceSelection source, {
    bool Function()? permitted,
  }) async {
    final store = widget.store, id = widget.bookId;
    final jump = ++_jumpEpoch;
    bool allowed() => jump == _jumpEpoch && permitted?.call() != false;
    if (store == null ||
        id != source.bookId ||
        !controller.isReady ||
        !allowed()) {
      return false;
    }
    final pages = await store.pdfPagesForRange(id!, source.start, source.end);
    if (!mounted || pages.isEmpty || !allowed()) return false;
    final indexed = pages.first;
    if (!await _goToPage(indexed.ordinal, permitted: allowed) ||
        !mounted ||
        !controller.isReady ||
        !allowed()) {
      return false;
    }
    final owner = _session, viewController = controller;
    bool current() =>
        mounted &&
        identical(owner, _session) &&
        identical(viewController, controller) &&
        allowed();
    return _request(() async {
      final viewIndex = _session.mapping.viewIndex(indexed.ordinal);
      if (viewIndex == null || !current()) return false;
      final text = await controller.loadPageText(viewIndex + 1);
      if (!current()) return false;
      if (text == null || pdfTextHash(text.fullText) != indexed.hash) {
        throw StateError('PDF 引用与文字索引不一致');
      }
      final a = (source.start - indexed.start).clamp(
        0,
        text.fullText.length - 1,
      );
      final z = (source.end - indexed.start).clamp(a + 1, text.fullText.length);
      await controller.textSelectionDelegate.setTextSelectionPointRange(
        PdfTextSelectionRange.fromPoints(
          PdfTextSelectionPoint(text, a),
          PdfTextSelectionPoint(text, z - 1),
        ),
      );
      if (!current()) return false;
      await controller.ensureVisible(
        PdfPageTextRange(
          pageText: text,
          start: a,
          end: z,
        ).bounds.toRectInDocument(
          page: _document!.pages[viewIndex],
          pageRect: controller.layout.pageLayouts[viewIndex],
        ),
        duration: Duration.zero,
        margin: 16,
      );
      if (!current()) return false;
      _reportLater();
      return true;
    });
  }

  Future<void> _jumpDialog() async {
    final field = TextEditingController(text: '${_page + 1}');
    try {
      final page = await showDialog<int>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('跳转 PDF 页码'),
          content: TextField(
            controller: field,
            autofocus: true,
            keyboardType: TextInputType.number,
            decoration: InputDecoration(labelText: '1–$_pages'),
            onSubmitted: (value) {
              final n = int.tryParse(value);
              if (n != null && n >= 1 && n <= _pages) {
                Navigator.pop(context, n - 1);
              }
            },
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () {
                final n = int.tryParse(field.text);
                if (n != null && n >= 1 && n <= _pages) {
                  Navigator.pop(context, n - 1);
                }
              },
              child: const Text('跳转'),
            ),
          ],
        ),
      );
      if (mounted && page != null) await goToPage(page);
    } finally {
      field.dispose();
    }
  }

  @override
  void didUpdateWidget(covariant PdfSurface oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.navigationHighlight != widget.navigationHighlight) {
      _epoch++;
      _navigationHighlightRects.clear();
      if (controller.isReady) controller.invalidate();
      _reportLater();
    }
    if (!widget.indexActive) _job?.cancel();
    if (oldWidget.marksRevision != widget.marksRevision) {
      _epoch++;
      _highlightRects.clear();
      if (controller.isReady) controller.invalidate();
      _reportLater();
    }
    if (oldWidget.active != widget.active) _changed();
    if (oldWidget.options != widget.options && _ready) {
      final current = currentPosition ?? PdfPosition(_page);
      unawaited(
        _navigate(
          oldWidget.options.fit != widget.options.fit
              ? PdfPosition(current.page)
              : current,
          widget.options,
        ),
      );
    }
  }

  /// Android can suspend frame production before didUpdateWidget is called.
  /// Lifecycle cancellation therefore also has a synchronous entry point.
  void pauseIndex() => _job?.cancel();

  @override
  Widget build(BuildContext context) => Column(
    children: [
      if (widget.store != null && (_index?.complete != true || _error != null))
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  _error != null
                      ? '文字索引：$_error'
                      : '本地文字索引 ${_index?.indexed ?? 0}/${_pages == 0 ? "…" : _pages} 页，不消耗 AI 用量',
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              TextButton(
                onPressed: !_ready || !widget.indexActive
                    ? null
                    : _job != null
                    ? () => _job?.cancel()
                    : _startIndex,
                child: Text(_job != null ? '暂停' : '继续'),
              ),
            ],
          ),
        ),
      Expanded(
        child: LayoutBuilder(
          builder: (context, constraints) {
            _trackViewportSize(constraints.biggest);
            return Listener(
              key: _viewport,
              onPointerDown: (_) {
                _jumpEpoch++;
                _pointerDown = true;
                _changed();
              },
              onPointerUp: (_) {
                _pointerDown = false;
                _changed();
              },
              onPointerCancel: (_) {
                _pointerDown = false;
                _changed();
              },
              child: PdfViewer(
                _session.ref,
                key: ObjectKey(_session),
                controller: controller,
                initialPageNumber: _restoreViewport?.$1 != null
                    ? _restoreViewport!.$1 + 1
                    : _session.singlePage != null
                    ? 1
                    : _page + 1,
                params: PdfViewerParams(
                  backgroundColor: Theme.of(context)
                      .colorScheme
                      .surfaceContainerHighest,
                  keyHandlerParams: PdfViewerKeyHandlerParams(
                    focusNode: _keyboardFocus,
                  ),
                  maxImageBytesCachedOnMemory:
                      (Platform.isAndroid ? 48 : 80) * 1024 * 1024,
                  maxTextBytesCachedOnMemory:
                      (Platform.isAndroid ? 8 : 12) * 1024 * 1024,
                  maxTextPagesCached: 16,
                  horizontalCacheExtent: .2,
                  verticalCacheExtent: .5,
                  behaviorControlParams: const PdfViewerBehaviorControlParams(
                    loadPageDimensionsOnDemand: true,
                  ),
                  pagePaintCallbacks: [
                    (canvas, rect, page) {
                      for (final highlight
                          in _highlightRects[page.pageNumber - 1] ??
                              const <PdfRect>[]) {
                        canvas.drawRect(
                          highlight.toRectInDocument(
                            page: page,
                            pageRect: rect,
                          ),
                          Paint()..color = const Color(0x55f1bc3b),
                        );
                      }
                      for (final highlight
                          in _navigationHighlightRects[page.pageNumber - 1] ??
                              const <PdfRect>[]) {
                        canvas.drawRect(
                          highlight.toRectInDocument(
                            page: page,
                            pageRect: rect,
                          ),
                          Paint()..color = const Color(0x779acbff),
                        );
                      }
                      final ready = controller.hasPagePreview(page.pageNumber);
                      final changed = ready
                          ? _readyImages.add(page.pageNumber)
                          : _readyImages.remove(page.pageNumber);
                      if (changed) _reportLater();
                    },
                  ],
                  onViewerReady: (doc, _) => unawaited(_viewerReady(doc)),
                  onPageChanged: (page) {
                    if (page == null || !mounted) return;
                    setState(
                      () => _page = _session.mapping.sourceIndex(page - 1),
                    );
                    widget.onPage?.call(_page);
                  },
                  linkHandlerParams: PdfLinkHandlerParams(
                    onLinkTap: (link) {
                      if (link.dest != null) {
                        unawaited(goToPage(link.dest!.pageNumber - 1));
                      }
                    },
                  ),
                  onKey: (_, key, real) {
                    final command =
                        HardwareKeyboard.instance.isControlPressed ||
                        HardwareKeyboard.instance.isMetaPressed;
                    if (command && key == LogicalKeyboardKey.keyA) return true;
                    if (command && key == LogicalKeyboardKey.keyC) {
                      if (real) unawaited(_copySelection());
                      return true;
                    }
                    if (_session.singlePage != null &&
                        !command &&
                        !HardwareKeyboard.instance.isShiftPressed &&
                        !HardwareKeyboard.instance.isAltPressed) {
                      final target =
                          key == LogicalKeyboardKey.arrowRight ||
                              key == LogicalKeyboardKey.pageDown ||
                              key == LogicalKeyboardKey.space
                          ? _page + 1
                          : key == LogicalKeyboardKey.arrowLeft ||
                                key == LogicalKeyboardKey.pageUp
                          ? _page - 1
                          : key == LogicalKeyboardKey.home
                          ? 0
                          : key == LogicalKeyboardKey.end
                          ? _pages - 1
                          : null;
                      if (target != null) {
                        if (real &&
                            _ready &&
                            _preparing == null &&
                            target >= 0 &&
                            target < _pages) {
                          unawaited(goToPage(target));
                        }
                        return true;
                      }
                    }
                    return null;
                  },
                  customizeContextMenuItems: (_, items) {
                    items.removeWhere(
                      (item) => item.type == ContextMenuButtonType.selectAll,
                    );
                    for (var i = 0; i < items.length; i++) {
                      if (items[i].type == ContextMenuButtonType.copy) {
                        items[i] = ContextMenuButtonItem(
                          type: ContextMenuButtonType.copy,
                          onPressed: () => unawaited(_copySelection()),
                        );
                      }
                    }
                  },
                  textSelectionParams: PdfTextSelectionParams(
                    onTextSelectionChange: _selectionChanged,
                  ),
                ),
              ),
            );
          },
        ),
      ),
      if (_pages > 0)
        ReaderFolio(
          children: [
            if (_session.singlePage != null)
              IconButton(
                tooltip: '上一页',
                onPressed: !_ready || _page == 0
                    ? null
                    : () => unawaited(goToPage(_page - 1)),
                icon: const Icon(Icons.chevron_left),
              ),
            Flexible(
              child: Tooltip(
                message: '跳转到指定页',
                child: TextButton(
                  onPressed: _jumpDialog,
                  child: Text(
                    '${_page + 1} / $_pages 页',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ),
            ),
            if (_session.singlePage != null)
              IconButton(
                tooltip: '下一页',
                onPressed: !_ready || _page >= _pages - 1
                    ? null
                    : () => unawaited(goToPage(_page + 1)),
                icon: const Icon(Icons.chevron_right),
              ),
          ],
        ),
    ],
  );

  @override
  void dispose() {
    _keyboardFocus.dispose();
    if (_viewerMounted?.isCompleted == false) _viewerMounted!.complete();
    _epoch++;
    _selectionEpoch++;
    _job?.cancel();
    _dwell.dispose();
    _recycleTimer?.cancel();
    unawaited(_documentEvents?.cancel());
    controller.removeListener(_changed);
    final session = _session, preparing = _preparing;
    final closing = Future<void>(() async {
      try {
        await _indexing;
      } catch (_) {
        /* The task has reported its failure. */
      }
      try {
        await preparing?.close();
        await _navigation;
        await _recycling;
      } finally {
        await session.close();
      }
    }).catchError((Object _) {});
    _pdfClosures.add(closing);
    unawaited(closing.whenComplete(() => _pdfClosures.remove(closing)));
    super.dispose();
  }
}
