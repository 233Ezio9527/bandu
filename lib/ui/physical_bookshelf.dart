import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import 'window_appearance.dart';

import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

import '../core/shelf_physics.dart';
import '../data/shelf_layout.dart';
import '../data/shelf_repository.dart';
import 'shelf_materials.dart';
import 'book_binding.dart';

/// A normal free drop preserves pose. Coordinates belong to the destination
/// container; a null seriesId moves the book out of its previous series.
class ShelfMove {
  const ShelfMove({
    required this.bookId,
    required this.shelfId,
    this.seriesId,
    this.beforeBookId,
    this.pose,
    this.x,
    this.y,
    this.initialPlacements = const {},
    this.initialSeries = const {},
    this.settledPlacements = const {},
    this.settledSeries = const {},
  });
  final int bookId;
  final String shelfId;
  final String? seriesId;
  final int? beforeBookId;
  final BookPose? pose;
  final double? x, y;
  final Map<int, BookPlacement> initialPlacements;
  final Map<String, ShelfSeries> initialSeries;
  final Map<int, BookPlacement> settledPlacements;
  final Map<String, ShelfSeries> settledSeries;
}

class ShelfSeriesMove {
  const ShelfSeriesMove({
    required this.seriesId,
    required this.shelfId,
    required this.x,
    required this.y,
    this.initialPlacements = const {},
    this.initialSeries = const {},
    this.settledPlacements = const {},
    this.settledSeries = const {},
  });
  final String seriesId, shelfId;
  final double x, y;
  final Map<int, BookPlacement> initialPlacements;
  final Map<String, ShelfSeries> initialSeries;
  final Map<int, BookPlacement> settledPlacements;
  final Map<String, ShelfSeries> settledSeries;
}

/// Presentation only: the owner validates and durably publishes each move.
class PhysicalBookshelf extends StatefulWidget {
  const PhysicalBookshelf({
    super.key,
    required this.books,
    required this.identities,
    required this.layout,
    required this.root,
    required this.onOpen,
    required this.onBookMenu,
    required this.onShelfMenu,
    required this.onRenameShelf,
    required this.onSeriesMenu,
    required this.onMove,
    required this.onMoveSeries,
    this.enabled = true,
    this.scrollController,
    this.poseCycleKey = LogicalKeyboardKey.keyR,
  });
  final List<ShelfBook> books;
  final Map<int, String> identities;
  final ShelfLayout layout;
  final Directory root;
  final ValueChanged<ShelfBook> onOpen;
  final void Function(
    ShelfBook,
    Offset,
    Map<int, BookPlacement>,
    Map<String, ShelfSeries>,
  )
  onBookMenu;
  final void Function(String, Offset) onShelfMenu;
  final ValueChanged<String> onRenameShelf;
  final void Function(ShelfSeries, Offset) onSeriesMenu;
  final ValueChanged<ShelfMove> onMove;
  final ValueChanged<ShelfSeriesMove> onMoveSeries;
  final bool enabled;
  final ScrollController? scrollController;
  final LogicalKeyboardKey poseCycleKey;

  @override
  State<PhysicalBookshelf> createState() => _PhysicalBookshelfState();
}

class _ShelfDrag {
  const _ShelfDrag.book(
    this.book,
    this.size, {
    this.availableWidth = double.infinity,
  }) : series = null;
  const _ShelfDrag.series(this.series, this.size)
    : book = null,
      availableWidth = double.infinity;
  final ShelfBook? book;
  final ShelfSeries? series;
  final Size size;
  final double availableWidth;
}

class _FreeItem {
  const _FreeItem(this.key, this.size, this.rank, {this.book, this.series});
  final String key;
  final Size size;
  final double rank;
  final ShelfBook? book;
  final ShelfSeries? series;
}

class _SurfaceLayout {
  const _SurfaceLayout({
    required this.items,
    required this.bodies,
    required this.result,
    required this.width,
    required this.height,
    required this.span,
  });
  final List<_FreeItem> items;
  final List<ShelfPhysicsItem> bodies;
  final ShelfPhysicsResult result;
  final double width, height, span;
}

class _PhysicalBookshelfState extends State<PhysicalBookshelf> {
  // Keep the old serialized y scale. The visible compartments are fixed-height
  // and every position is resolved by gravity before it is painted.
  static const _shelfSpan = 8192.0, _seriesSpan = 4096.0;
  static const _shelfHeight = 300.0,
      _seriesHeight = 268.0,
      _seriesInnerHeight = 226.0;
  static const _seriesHeader = 36.0, _seriesInset = 10.0;
  static const _leanAngle = .17;
  _ShelfDrag? _dragging;
  Timer? _scrollTimer;
  double _scrollStep = 0;
  DateTime? _lastDragEnd;
  final _bookSeeds = <int, BookPlacement>{};
  final _seriesSeeds = <String, ShelfSeries>{};
  Map<int, BookPlacement> _dragBookSeeds = const {};
  Map<String, ShelfSeries> _dragSeriesSeeds = const {};
  final _surfaces = <String, _SurfaceLayout>{};
  String? _hoverSurface;
  Offset? _hoverPoint;
  ShelfPhysicsResult? _hoverResult;
  final _surfaceKeys = <String, GlobalKey>{};
  final _dragFocus = FocusNode(
    debugLabel: 'Bookshelf drag',
    skipTraversal: true,
  );
  final _dragPreview = ValueNotifier<int>(0);
  FocusNode? _previousFocus;
  BookPose? _dragPose;
  Offset _dragAnchor = Offset.zero;
  Offset _grabFraction = Offset.zero;
  Offset? _lastHoverOffset;
  double _dragAvailableWidth = double.infinity;

  @override
  void initState() {
    super.initState();
    HardwareKeyboard.instance.addHandler(_handleDragKey);
  }

  bool _handleDragKey(KeyEvent event) {
    final data = _dragging;
    if (!mounted ||
        !widget.enabled ||
        data?.book == null ||
        event is! KeyDownEvent ||
        event.logicalKey != widget.poseCycleKey ||
        HardwareKeyboard.instance.isControlPressed ||
        HardwareKeyboard.instance.isAltPressed ||
        HardwareKeyboard.instance.isMetaPressed ||
        HardwareKeyboard.instance.isShiftPressed) {
      return false;
    }
    final focused = FocusManager.instance.primaryFocus?.context;
    if (focused?.widget is EditableText ||
        focused?.findAncestorWidgetOfExactType<EditableText>() != null) {
      return false;
    }
    final current = _dragPose ?? _placement(data!.book!).pose;
    setState(
      () => _dragPose =
          BookPose.values[(current.index + 1) % BookPose.values.length],
    );
    _dragPreview.value++;
    final surface = _hoverSurface, offset = _lastHoverOffset;
    if (surface != null && offset != null) {
      _updateLanding(surface, data!, offset);
    }
    return true;
  }

  BookPose? _activePose(_ShelfDrag data, [BookPose? override]) =>
      override ??
      (data.book != null && _dragging?.book?.book.id == data.book!.book.id
          ? _dragPose
          : null);

  bool _ownsDrag(_ShelfDrag data) =>
      mounted && widget.enabled && identical(_dragging, data);

  Offset _feedbackShift(_ShelfDrag data, double availableWidth) {
    if (data.book == null) return Offset.zero;
    final size = _bookSize(data.book!, availableWidth, pose: _activePose(data));
    return _dragAnchor -
        Offset(size.width * _grabFraction.dx, size.height * _grabFraction.dy);
  }

  bool get _touch =>
      defaultTargetPlatform == TargetPlatform.android ||
      defaultTargetPlatform == TargetPlatform.iOS;
  bool get _dark => Theme.of(context).brightness == Brightness.dark;
  Color get _wall => _dark ? const Color(0xff33372f) : const Color(0xffeee8dc);
  ShelfWoodPalette get _palette =>
      ShelfWoodPalette.forBrightness(Theme.of(context).brightness);

  BookPlacement _placement(ShelfBook item) =>
      widget.layout.books[widget.identities[item.book.id]] ??
      BookPlacement(
        shelfId: widget.layout.levels.first.id,
        position: item.rank,
      );

  Offset _menuAnchor(BuildContext buttonContext) {
    final object = buttonContext.findRenderObject();
    return object is RenderBox
        ? object.localToGlobal(Offset(0, object.size.height))
        : Offset.zero;
  }

  double _bookWidth(ShelfBook book) => 44.0 + (book.book.id % 3) * 3;
  double _bookHeight(ShelfBook book) => 176.0 + (book.book.id % 5) * 6;
  Size _bookSize(ShelfBook book, double available, {BookPose? pose}) {
    pose ??= _placement(book).pose;
    if (pose == BookPose.flat) return Size(math.min(182, available), 40);
    final width = _bookWidth(book), height = _bookHeight(book);
    if (pose == BookPose.upright) return Size(width, height);
    return Size(
      width * math.cos(_leanAngle) + height * math.sin(_leanAngle),
      height * math.cos(_leanAngle) + width * math.sin(_leanAngle),
    );
  }

  double _seriesWidth(double available) => math.min(340, available);
  List<ShelfBook> _seriesBooks(String id) =>
      widget.books.where((book) => _placement(book).seriesId == id).toList()
        ..sort(
          (a, b) => _placement(a).position.compareTo(_placement(b).position),
        );

  Offset _normalize(Offset point, Size item, double width, double span) =>
      Offset(
        width > item.width
            ? (point.dx / (width - item.width)).clamp(0, 1).toDouble()
            : 0,
        (point.dy / span).clamp(0, 1).toDouble(),
      );

  ShelfPhysicsItem _body(_FreeItem item, double x, double y, {BookPose? pose}) {
    pose ??= item.book == null ? null : _placement(item.book!).pose;
    final leaning = pose == BookPose.leanLeft || pose == BookPose.leanRight;
    return ShelfPhysicsItem(
      id: item.key,
      x: x,
      y: y,
      width: item.size.width,
      height: item.size.height,
      order: item.rank,
      floorOnly: item.series != null,
      canSupport: !leaning,
      shape: leaning
          ? rotatedShelfFootprint(
              width: _bookWidth(item.book!),
              height: _bookHeight(item.book!),
              radians: pose == BookPose.leanLeft ? -_leanAngle : _leanAngle,
            )
          : const [],
      contactX: !leaning
          ? null
          : pose == BookPose.leanLeft
          ? _bookHeight(item.book!) * math.sin(_leanAngle)
          : _bookWidth(item.book!) * math.cos(_leanAngle),
    );
  }

  _SurfaceLayout _solve(
    String id,
    List<_FreeItem> items,
    double width,
    double height,
    double span,
  ) {
    items.sort((a, b) => a.rank.compareTo(b.rank));
    final bodies = <ShelfPhysicsItem>[];
    var nextX = 0.0;
    for (final item in items) {
      if (nextX + item.size.width > width) nextX = 0;
      final book = item.book == null ? null : _placement(item.book!);
      final savedX = book?.x ?? item.series?.x;
      final savedY = book?.y ?? item.series?.y;
      final x = savedX == null
          ? nextX
          : savedX * math.max(0, width - item.size.width);
      final y = savedY == null ? height - item.size.height : savedY * span;
      bodies.add(_body(item, x, y));
      nextX += item.size.width + 8;
    }
    final result = settleShelf(width: width, height: height, items: bodies);
    for (var i = 0; i < items.length; i++) {
      final item = items[i], rect = result.placements[item.key];
      final point = _normalize(
        rect == null
            ? Offset(bodies[i].x, bodies[i].y)
            : Offset(rect.left, rect.top),
        item.size,
        width,
        span,
      );
      if (item.book != null) {
        _bookSeeds[item.book!.book.id] = _placement(item.book!)
            .copyWith(x: point.dx, y: point.dy);
      } else {
        _seriesSeeds[item.series!.id] = item.series!.copyWith(
          x: point.dx,
          y: point.dy,
        );
      }
    }
    final layout = _SurfaceLayout(
      items: items,
      bodies: bodies,
      result: result,
      width: width,
      height: height,
      span: span,
    );
    _surfaces[id] = layout;
    return layout;
  }

  Size _seriesSize(ShelfSeries series, double available) {
    final width = _seriesWidth(available);
    final inner = math.max(80.0, width - _seriesInset * 2);
    _solve(
      'series:${series.id}',
      [
        for (final book in _seriesBooks(series.id))
          _FreeItem(
            'b${book.book.id}',
            _bookSize(book, inner),
            _placement(book).position,
            book: book,
          ),
      ],
      inner,
      _seriesInnerHeight,
      _seriesSpan,
    );
    return Size(width, _seriesHeight);
  }

  _FreeItem _dragItem(_ShelfDrag data, double width, {BookPose? pose}) =>
      data.book != null
      ? _FreeItem(
          'b${data.book!.book.id}',
          _bookSize(data.book!, width, pose: _activePose(data, pose)),
          _placement(data.book!).position,
          book: data.book,
        )
      : _FreeItem(
          's${data.series!.id}',
          Size(_seriesWidth(width), _seriesHeight),
          data.series!.position,
          series: data.series,
        );

  Iterable<ShelfPhysicsItem> _currentBodies(
    _SurfaceLayout layout, {
    String? except,
  }) sync* {
    for (final body in layout.bodies) {
      final rect = layout.result.placements[body.id];
      if (rect == null || body.id == except) continue;
      yield ShelfPhysicsItem(
        id: body.id,
        x: rect.left,
        y: rect.top,
        width: body.width,
        height: body.height,
        order: body.order,
        floorOnly: body.floorOnly,
        contactX: body.contactX,
        canSupport: body.canSupport,
        shape: body.shape,
      );
    }
  }

  ShelfPhysicsResult? _landing(
    _ShelfDrag data,
    _SurfaceLayout layout,
    Offset point, {
    BookPose? pose,
  }) {
    pose = _activePose(data, pose);
    final item = _dragItem(data, layout.width, pose: pose);
    return tryDropShelf(
      width: layout.width,
      height: layout.height,
      items: _currentBodies(layout),
      candidate: _body(item, point.dx, point.dy, pose: pose),
      snapDistance: 4,
    );
  }

  ({Map<int, BookPlacement> books, Map<String, ShelfSeries> series})
  _settledUpdates(
    _ShelfDrag data,
    _SurfaceLayout destination,
    ShelfPhysicsResult result,
  ) {
    final books = <int, BookPlacement>{}, series = <String, ShelfSeries>{};
    final movedKey = _dragItem(data, destination.width).key;
    void collect(_SurfaceLayout layout, ShelfPhysicsResult positions) {
      for (final item in layout.items) {
        if (item.key == movedKey) continue;
        final rect = positions.placements[item.key];
        if (rect == null) continue;
        final point = _normalize(
          Offset(rect.left, rect.top),
          item.size,
          layout.width,
          layout.span,
        );
        if (item.book != null) {
          books[item.book!.book.id] = _placement(item.book!)
              .copyWith(x: point.dx, y: point.dy);
        } else {
          series[item.series!.id] = item.series!.copyWith(
            x: point.dx,
            y: point.dy,
          );
        }
      }
    }

    final previous = data.book == null ? null : _placement(data.book!);
    final sourceId = data.series != null
        ? 'shelf:${data.series!.shelfId}'
        : previous!.seriesId == null
        ? 'shelf:${previous.shelfId}'
        : 'series:${previous.seriesId}';
    final source = _surfaces[sourceId];
    if (source != null && !identical(source, destination)) {
      collect(
        source,
        settleShelf(
          width: source.width,
          height: source.height,
          items: _currentBodies(source, except: movedKey),
        ),
      );
    }
    collect(destination, result);
    return (books: Map.unmodifiable(books), series: Map.unmodifiable(series));
  }

  void _noSpace() {
    final messenger = ScaffoldMessenger.maybeOf(context);
    messenger?.hideCurrentSnackBar();
    messenger?.showSnackBar(
      const SnackBar(
        content: Text('这里放不下，或下方支撑不足。请换个位置或移到另一层书架。'),
        duration: Duration(seconds: 3),
      ),
    );
  }

  void _drop(
    _ShelfDrag data,
    _SurfaceLayout layout,
    Offset point,
    String shelfId, {
    String? seriesId,
    BookPose? pose,
  }) {
    if (!_ownsDrag(data)) return;
    pose = _activePose(data, pose);
    final result = _landing(data, layout, point, pose: pose);
    final item = _dragItem(data, layout.width, pose: pose);
    final rect = result?.placements[item.key];
    if (rect == null) {
      _noSpace();
      return;
    }
    final normalized = _normalize(
      Offset(rect.left, rect.top),
      item.size,
      layout.width,
      layout.span,
    );
    final settled = _settledUpdates(data, layout, result!);
    if (data.book != null) {
      widget.onMove(
        ShelfMove(
          bookId: data.book!.book.id,
          shelfId: shelfId,
          seriesId: seriesId,
          x: normalized.dx,
          y: normalized.dy,
          pose: pose,
          initialPlacements: _dragBookSeeds,
          initialSeries: _dragSeriesSeeds,
          settledPlacements: settled.books,
          settledSeries: settled.series,
        ),
      );
    } else {
      widget.onMoveSeries(
        ShelfSeriesMove(
          seriesId: data.series!.id,
          shelfId: shelfId,
          x: normalized.dx,
          y: normalized.dy,
          initialPlacements: _dragBookSeeds,
          initialSeries: _dragSeriesSeeds,
          settledPlacements: settled.books,
          settledSeries: settled.series,
        ),
      );
    }
  }

  void _beginDrag(_ShelfDrag data) {
    _dragBookSeeds = Map.unmodifiable(_bookSeeds);
    _dragSeriesSeeds = Map.unmodifiable(_seriesSeeds);
    _previousFocus = FocusManager.instance.primaryFocus;
    _dragFocus.requestFocus();
    setState(() {
      _dragging = data;
      _dragPose = data.book == null ? null : _placement(data.book!).pose;
      _dragAvailableWidth = data.availableWidth;
    });
    _dragPreview.value++;
    _scrollTimer?.cancel();
    _scrollTimer = Timer.periodic(const Duration(milliseconds: 24), (_) {
      final controller = widget.scrollController;
      if (!mounted ||
          controller == null ||
          !controller.hasClients ||
          _scrollStep == 0) {
        return;
      }
      final position = controller.position;
      final next = (position.pixels + _scrollStep).clamp(
        position.minScrollExtent,
        position.maxScrollExtent,
      );
      if (next != position.pixels) controller.jumpTo(next);
      final hover = _hoverSurface, offset = _lastHoverOffset;
      if (hover != null && offset != null && _dragging != null) {
        _updateLanding(hover, _dragging!, offset);
      }
    });
  }

  void _updateDrag(DragUpdateDetails details) {
    final controller = widget.scrollController;
    if (controller == null || !controller.hasClients) return;
    final render = Scrollable.maybeOf(context)?.context.findRenderObject();
    if (render is! RenderBox || !render.hasSize) return;
    final local = render.globalToLocal(details.globalPosition);
    const edge = 72.0;
    _scrollStep = local.dy < edge
        ? -((edge - local.dy) / 5).clamp(2, 20).toDouble()
        : local.dy > render.size.height - edge
        ? ((local.dy - render.size.height + edge) / 5).clamp(2, 20).toDouble()
        : 0;
  }

  void _endDrag() {
    _scrollTimer?.cancel();
    _scrollTimer = null;
    _scrollStep = 0;
    _lastDragEnd = DateTime.now();
    if (mounted &&
        _previousFocus?.context?.mounted == true &&
        _previousFocus!.canRequestFocus) {
      _previousFocus!.requestFocus();
    }
    _previousFocus = null;
    if (mounted) {
      setState(() {
        _dragging = null;
        _hoverSurface = null;
        _hoverPoint = null;
        _hoverResult = null;
        _dragPose = null;
        _lastHoverOffset = null;
      });
    }
  }

  void _open(ShelfBook book) {
    if (!widget.enabled || _dragging != null) return;
    if (_lastDragEnd != null &&
        DateTime.now().difference(_lastDragEnd!).inMilliseconds < 350) {
      return;
    }
    widget.onOpen(book);
  }

  @override
  void didUpdateWidget(covariant PhysicalBookshelf oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!widget.enabled && _dragging != null) {
      _scrollTimer?.cancel();
      _scrollTimer = null;
      _scrollStep = 0;
      _dragging = null;
      _hoverSurface = null;
      _dragPose = null;
    }
    if (oldWidget.root.path != widget.root.path) _surfaces.clear();
  }

  @override
  void dispose() {
    _scrollTimer?.cancel();
    HardwareKeyboard.instance.removeHandler(_handleDragKey);
    _dragPreview.dispose();
    _dragFocus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      _bookSeeds.clear();
      _seriesSeeds.clear();
      _surfaces.clear();
      if (widget.layout.levels.isEmpty) return const SizedBox.shrink();
      final width = math.max(100.0, constraints.maxWidth - 28);
      final waiting = <String, _FreeItem>{};
      final levels = [
        for (final level in widget.layout.levels) _level(level, width, waiting),
      ];
      return Focus(
        focusNode: _dragFocus,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            ShelfCabinetSurface(
              palette: _palette,
              sideWidth: 14,
              topInset: 8,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  ShelfPlank(palette: _palette, height: 8),
                  ...levels,
                ],
              ),
            ),
            _overflow(waiting.values.toList()),
          ],
        ),
      );
    },
  );

  Widget _level(
    ShelfLevel level,
    double width,
    Map<String, _FreeItem> waiting,
  ) {
    final groups = widget.layout.series
        .where((s) => s.shelfId == level.id)
        .toList();
    final groupIds = groups.map((s) => s.id).toSet();
    final books = widget.books.where((book) {
      final p = _placement(book);
      return p.shelfId == level.id && !groupIds.contains(p.seriesId);
    });
    final layout = _solve(
      'shelf:${level.id}',
      [
        for (final book in books)
          _FreeItem(
            'b${book.book.id}',
            _bookSize(book, width),
            _placement(book).position,
            book: book,
          ),
        for (final series in groups)
          _FreeItem(
            's${series.id}',
            _seriesSize(series, width),
            series.position,
            series: series,
          ),
      ],
      width,
      _shelfHeight,
      _shelfSpan,
    );
    for (final item in layout.items) {
      if (layout.result.rejectedIds.contains(item.key)) {
        waiting[item.key] = item;
      }
    }
    for (final series in groups) {
      final inside = _surfaces['series:${series.id}']!;
      for (final item in inside.items) {
        if (inside.result.rejectedIds.contains(item.key) ||
            waiting.containsKey('s${series.id}')) {
          waiting[item.key] = item;
        }
      }
    }
    return GestureDetector(
      key: ValueKey('level-${level.id}'),
      behavior: HitTestBehavior.translucent,
      onSecondaryTapDown: widget.enabled
          ? (d) => widget.onShelfMenu(level.id, d.globalPosition)
          : null,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14),
            child: _surface(
              surfaceId: 'shelf:${level.id}',
              shelfId: level.id,
              layout: layout,
            ),
          ),
          SizedBox(
            height: 32,
            child: Stack(
              children: [
                Positioned.fill(
                  child: ShelfPlank(palette: _palette, height: 32),
                ),
                Positioned(
                  left: 24,
                  top: 5,
                  height: 22,
                  child: ConstrainedBox(
                    constraints: BoxConstraints(
                      maxWidth: math.min(240, math.max(80, width - 72)),
                    ),
                    child: ShelfNameplate(
                      label: level.name,
                      onPressed: widget.enabled
                          ? () => widget.onRenameShelf(level.id)
                          : null,
                    ),
                  ),
                ),
                Positioned(
                  right: 16,
                  top: 0,
                  width: 32,
                  height: 32,
                  child: Builder(
                    builder: (buttonContext) => IconButton(
                      tooltip: '管理书架层',
                      padding: EdgeInsets.zero,
                      visualDensity: VisualDensity.compact,
                      onPressed: widget.enabled
                          ? () => widget.onShelfMenu(
                              level.id,
                              _menuAnchor(buttonContext),
                            )
                          : null,
                      icon: Icon(
                        Icons.more_horiz,
                        size: 18,
                        color: WindowAppearance.of(context).foreground(
                          Color.lerp(_palette.edge, Colors.black, .35)!,
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  List<Widget> _surfaceChildren(
    _SurfaceLayout layout,
    String surfaceId, {
    bool interactive = true,
  }) {
    final preview = interactive && _hoverSurface == surfaceId
        ? _hoverResult
        : null;
    final placement = preview?.placements ?? layout.result.placements;
    final draggedKey = _dragging == null
        ? null
        : _dragItem(_dragging!, layout.width).key;
    final children = <Widget>[];
    for (final item in layout.items) {
      final held = interactive && preview != null && item.key == draggedKey;
      final rect = held
          ? layout.result.placements[item.key]
          : placement[item.key];
      if (rect == null) continue;
      final body = layout.bodies.firstWhere((body) => body.id == item.key);
      final shadowWidth = body.contactX == null ? rect.width + 6 : 16.0;
      final shadowLeft = body.contactX == null
          ? rect.left - 3
          : rect.left + body.contactX! - 8;
      if (!held) {
        children.add(
          Positioned(
            left: shadowLeft,
            top: rect.bottom - 4,
            width: shadowWidth,
            height: 4,
            child: IgnorePointer(
              child: CustomPaint(
                painter: ShelfContactShadowPainter(
                  color: WindowAppearance.of(context)
                      .background(_palette.shadow),
                  strength: .8,
                ),
              ),
            ),
          ),
        );
      }
      children.add(
        Positioned(
          key: ValueKey(item.key),
          left: rect.left,
          top: rect.top,
          width: rect.width,
          height: rect.height,
          child: Opacity(
            opacity: held ? 0 : 1,
            child: item.book != null
                ? interactive
                      ? _draggableBook(
                          item.book!,
                          item.size,
                          availableWidth: layout.width,
                        )
                      : _bookFace(item.book!, item.size, interactive: false)
                : interactive
                ? _seriesWidget(item.series!, item.size)
                : _seriesFeedback(item.series!, item.size),
          ),
        ),
      );
    }
    return children;
  }

  void _updateLanding(String surfaceId, _ShelfDrag data, Offset globalOffset) {
    final layout = _surfaces[surfaceId];
    final box = _surfaceKeys[surfaceId]?.currentContext?.findRenderObject();
    if (!_ownsDrag(data) ||
        layout == null ||
        box is! RenderBox ||
        !box.hasSize) {
      return;
    }
    if (data.book != null && _dragAvailableWidth != layout.width) {
      _dragAvailableWidth = layout.width;
      _dragPreview.value++;
    }
    final point = box.globalToLocal(
      globalOffset + _feedbackShift(data, layout.width),
    );
    final item = _dragItem(data, layout.width),
        result = _landing(data, layout, point);
    final rect = result?.placements[item.key];
    setState(() {
      _hoverSurface = surfaceId;
      _lastHoverOffset = globalOffset;
      _hoverResult = result;
      _hoverPoint = rect == null
          ? Offset(
              point.dx
                  .clamp(0, math.max(0, layout.width - item.size.width))
                  .toDouble(),
              point.dy
                  .clamp(0, math.max(0, layout.height - item.size.height))
                  .toDouble(),
            )
          : Offset(rect.left, rect.top);
    });
  }

  void _acceptAt(
    String surfaceId,
    _ShelfDrag data,
    Offset globalOffset,
    String shelfId, {
    String? seriesId,
  }) {
    final layout = _surfaces[surfaceId];
    final box = _surfaceKeys[surfaceId]?.currentContext?.findRenderObject();
    if (layout == null || box is! RenderBox || !box.hasSize) return;
    _drop(
      data,
      layout,
      box.globalToLocal(globalOffset + _feedbackShift(data, layout.width)),
      shelfId,
      seriesId: seriesId,
    );
  }

  void _leaveSurface(String surfaceId) {
    if (_hoverSurface == surfaceId && mounted) {
      setState(() {
        _hoverSurface = null;
        _hoverPoint = null;
        _hoverResult = null;
        _lastHoverOffset = null;
      });
    }
  }

  Widget _surface({
    required String surfaceId,
    required String shelfId,
    String? seriesId,
    required _SurfaceLayout layout,
  }) => DragTarget<_ShelfDrag>(
    onWillAcceptWithDetails: (details) =>
        _ownsDrag(details.data) &&
        (details.data.book != null || seriesId == null),
    onMove: (details) {
      if (seriesId != null && details.data.book == null) return;
      _updateLanding(surfaceId, details.data, details.offset);
    },
    onLeave: (_) => _leaveSurface(surfaceId),
    onAcceptWithDetails: (details) => _acceptAt(
      surfaceId,
      details.data,
      details.offset,
      shelfId,
      seriesId: seriesId,
    ),
    builder: (context, candidates, rejected) => SizedBox(
      key: _surfaceKeys.putIfAbsent(surfaceId, GlobalKey.new),
      width: layout.width,
      height: layout.height,
      child: ClipRect(
        child: Stack(
          children: [
            const Positioned.fill(child: ColoredBox(color: Colors.transparent)),
            ..._surfaceChildren(layout, surfaceId),
            if (_hoverSurface == surfaceId &&
                _hoverPoint != null &&
                _dragging != null)
              _landingGhost(_dragging!, layout),
          ],
        ),
      ),
    ),
  );

  Widget _landingGhost(_ShelfDrag data, _SurfaceLayout layout) {
    final item = _dragItem(data, layout.width), fits = _hoverResult != null;
    final color = fits
        ? Theme.of(context).colorScheme.primary
        : Theme.of(context).colorScheme.error;
    return Positioned(
      left: _hoverPoint!.dx,
      top: _hoverPoint!.dy,
      width: item.size.width,
      height: item.size.height,
      child: IgnorePointer(
        child: Stack(
          children: [
            if (fits)
              Positioned.fill(
                child: Opacity(
                  opacity: .32,
                  child: item.book != null
                      ? _bookFace(
                          item.book!,
                          item.size,
                          interactive: false,
                          pose: _activePose(data),
                        )
                      : _seriesFeedback(item.series!, item.size),
                ),
              ),
            Positioned.fill(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: color.withValues(alpha: .08),
                  border: Border.all(color: color, width: 1.5),
                ),
              ),
            ),
            if (!fits) Center(child: Icon(Icons.block, color: color, size: 24)),
          ],
        ),
      ),
    );
  }

  Widget _overflow(List<_FreeItem> items) => SizedBox(
    height: items.isEmpty ? 0 : 48,
    child: items.isEmpty
        ? null
        : Row(
            children: [
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 8),
                child: Text(
                  '待放置 ${items.length}',
                  style: TextStyle(
                    fontSize: 11,
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                  ),
                ),
              ),
              Expanded(
                child: SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    children: [
                      for (final item in items)
                        Padding(
                          padding: const EdgeInsets.only(right: 6),
                          child: Builder(
                            builder: (chipContext) {
                              void menu() {
                                if (item.book != null) {
                                  widget.onBookMenu(
                                    item.book!,
                                    _menuAnchor(chipContext),
                                    Map.unmodifiable(_bookSeeds),
                                    Map.unmodifiable(_seriesSeeds),
                                  );
                                } else {
                                  widget.onSeriesMenu(
                                    item.series!,
                                    _menuAnchor(chipContext),
                                  );
                                }
                              }

                              final data = item.book != null
                                  ? _ShelfDrag.book(
                                      item.book,
                                      item.size,
                                      availableWidth: _sourceWidth(item.book!),
                                    )
                                  : _ShelfDrag.series(item.series, item.size);
                              return _dragWidget(
                                data: data,
                                anchor: (_, _, _) =>
                                    Offset(item.size.width / 2, 16),
                                feedback: Material(
                                  type: MaterialType.transparency,
                                  child: SizedBox.fromSize(
                                    size: item.size,
                                    child: IgnorePointer(
                                      child: item.book != null
                                          ? _bookFace(
                                              item.book!,
                                              item.size,
                                              interactive: false,
                                            )
                                          : _seriesFeedback(
                                              item.series!,
                                              item.size,
                                            ),
                                    ),
                                  ),
                                ),
                                child: GestureDetector(
                                  onSecondaryTapDown: widget.enabled
                                      ? (_) => menu()
                                      : null,
                                  child: InputChip(
                                    onPressed: widget.enabled ? menu : null,
                                    avatar: Icon(
                                      item.book != null
                                          ? Icons.book_outlined
                                          : Icons.collections_bookmark_outlined,
                                      size: 15,
                                    ),
                                    label: SizedBox(
                                      width: 96,
                                      child: Text(
                                        item.book?.book.title ??
                                            item.series!.name,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: const TextStyle(fontSize: 11),
                                      ),
                                    ),
                                  ),
                                ),
                              );
                            },
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ],
          ),
  );

  Widget _seriesFrame(
    ShelfSeries series,
    Size size,
    Widget header,
    Widget inside,
  ) => SizedBox.fromSize(
    size: size,
    child: Stack(
      children: [
        Positioned.fill(
          child: DecoratedBox(
            decoration: BoxDecoration(
              color: WindowAppearance.of(context)
                  .background(_wall.withValues(alpha: .62)),
              border: Border(
                left: BorderSide(
                  color: WindowAppearance.of(context).background(_palette.edge),
                  width: 3,
                ),
                right: BorderSide(
                  color: WindowAppearance.of(context).background(_palette.edge),
                  width: 3,
                ),
              ),
            ),
          ),
        ),
        Positioned(
          left: 7,
          right: 5,
          top: 0,
          height: _seriesHeader,
          child: header,
        ),
        Positioned(
          left: _seriesInset,
          top: _seriesHeader,
          width: size.width - _seriesInset * 2,
          height: _seriesInnerHeight,
          child: inside,
        ),
        Positioned(
          left: 0,
          right: 0,
          bottom: 0,
          height: 6,
          child: ShelfPlank(
            palette: _palette,
            height: 6,
            seed: series.id.hashCode,
          ),
        ),
      ],
    ),
  );

  Widget _seriesFeedback(ShelfSeries series, Size size) {
    final layout = _surfaces['series:${series.id}'];
    return _seriesFrame(
      series,
      size,
      Align(
        alignment: Alignment.centerLeft,
        child: Text(
          series.name,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
        ),
      ),
      layout == null
          ? const SizedBox.shrink()
          : ClipRect(
              child: Stack(
                children: _surfaceChildren(
                  layout,
                  'series:${series.id}',
                  interactive: false,
                ),
              ),
            ),
    );
  }

  Widget _seriesWidget(ShelfSeries series, Size size) {
    final layout = _surfaces['series:${series.id}']!;
    final data = _ShelfDrag.series(series, size);
    final feedback = Material(
      type: MaterialType.transparency,
      child: IgnorePointer(child: _seriesFeedback(series, size)),
    );
    return Builder(
      builder: (seriesContext) {
        Offset relative(Offset global) =>
            (seriesContext.findRenderObject()! as RenderBox).globalToLocal(
              global,
            );
        final handle = Tooltip(
          message: _touch ? '长按拖动整个系列' : '拖动整个系列',
          child: MouseRegion(
            cursor: widget.enabled
                ? SystemMouseCursors.grab
                : SystemMouseCursors.basic,
            child: SizedBox(
              height: _seriesHeader,
              child: Row(
                children: [
                  const Icon(Icons.drag_indicator, size: 18),
                  const SizedBox(width: 3),
                  Expanded(
                    child: Text(
                      series.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
        return DragTarget<_ShelfDrag>(
          onWillAcceptWithDetails: (details) =>
              _ownsDrag(details.data) && details.data.book != null,
          onMove: (details) {
            if (details.data.book != null) {
              _updateLanding(
                'series:${series.id}',
                details.data,
                details.offset,
              );
            }
          },
          onLeave: (_) => _leaveSurface('series:${series.id}'),
          onAcceptWithDetails: (details) => _acceptAt(
            'series:${series.id}',
            details.data,
            details.offset,
            series.shelfId,
            seriesId: series.id,
          ),
          builder: (context, candidates, rejected) => GestureDetector(
            onSecondaryTapDown: widget.enabled
                ? (d) => widget.onSeriesMenu(series, d.globalPosition)
                : null,
            child: Opacity(
              opacity: _dragging?.series?.id == series.id ? .25 : 1,
              child: _seriesFrame(
                series,
                size,
                Row(
                  children: [
                    Expanded(
                      child: _dragWidget(
                        data: data,
                        feedback: feedback,
                        child: handle,
                        anchor: (_, _, global) => relative(global),
                      ),
                    ),
                    Builder(
                      builder: (buttonContext) => IconButton(
                        tooltip: '管理系列',
                        visualDensity: VisualDensity.compact,
                        padding: EdgeInsets.zero,
                        constraints: const BoxConstraints(
                          minWidth: 32,
                          minHeight: _seriesHeader,
                        ),
                        onPressed: widget.enabled
                            ? () => widget.onSeriesMenu(
                                series,
                                _menuAnchor(buttonContext),
                              )
                            : null,
                        icon: const Icon(Icons.more_horiz, size: 17),
                      ),
                    ),
                  ],
                ),
                _surface(
                  surfaceId: 'series:${series.id}',
                  shelfId: series.shelfId,
                  seriesId: series.id,
                  layout: layout,
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _bookFace(
    ShelfBook book,
    Size size, {
    bool interactive = true,
    BookPose? pose,
  }) {
    final placement = _placement(book);
    pose ??= placement.pose;
    final face = _Spine(
      book: book,
      pose: pose,
      spineFile: placement.spineCover.isEmpty
          ? null
          : File(
              p.join(widget.root.path, 'shelf-spines', placement.spineCover),
            ),
      enabled: widget.enabled && interactive,
      onOpen: () => _open(book),
      onMenu: (at) => widget.onBookMenu(
        book,
        at,
        Map.unmodifiable(_bookSeeds),
        Map.unmodifiable(_seriesSeeds),
      ),
    );
    if (pose == BookPose.flat || pose == BookPose.upright) return face;
    // Rotating a centered W×H rectangle inside its exact analytic AABB makes
    // its lowest corner coincide with the solver's support plane, without pads.
    return Center(
      child: OverflowBox(
        minWidth: _bookWidth(book),
        maxWidth: _bookWidth(book),
        minHeight: _bookHeight(book),
        maxHeight: _bookHeight(book),
        child: Transform.rotate(
          angle: pose == BookPose.leanLeft ? -_leanAngle : _leanAngle,
          child: SizedBox(
            width: _bookWidth(book),
            height: _bookHeight(book),
            child: face,
          ),
        ),
      ),
    );
  }

  Widget _draggableBook(
    ShelfBook book,
    Size size, {
    required double availableWidth,
  }) {
    final data = _ShelfDrag.book(book, size, availableWidth: availableWidth);
    final face = _bookFace(book, size);
    return _dragWidget(
      data: data,
      child: face,
      faded: Opacity(opacity: .2, child: face),
      feedback: Material(
        type: MaterialType.transparency,
        child: Opacity(
          opacity: .92,
          child: SizedBox.fromSize(
            size: size,
            child: IgnorePointer(
              child: _bookFace(book, size, interactive: false),
            ),
          ),
        ),
      ),
    );
  }

  double _sourceWidth(ShelfBook book) {
    final placement = _placement(book);
    return _surfaces[placement.seriesId == null
                ? 'shelf:${placement.shelfId}'
                : 'series:${placement.seriesId}']
            ?.width ??
        double.infinity;
  }

  Widget _liveBookFeedback(_ShelfDrag data) => Builder(
    builder: (context) {
      // Flutter may keep a drag avatar alive after its source is disposed.
      // Check before mounting its listener as well as before each later rebuild.
      if (!mounted) return const SizedBox.shrink();
      return ValueListenableBuilder<int>(
        valueListenable: _dragPreview,
        builder: (context, value, child) {
          if (!mounted) return const SizedBox.shrink();
          final pose = _activePose(data),
              size = _bookSize(
                data.book!,
                _dragAvailableWidth,
                pose: _activePose(data),
              );
          return Material(
            type: MaterialType.transparency,
            child: Transform.translate(
              offset: _feedbackShift(data, _dragAvailableWidth),
              child: Opacity(
                opacity: .92,
                child: SizedBox.fromSize(
                  size: size,
                  child: IgnorePointer(
                    child: _bookFace(
                      data.book!,
                      size,
                      interactive: false,
                      pose: pose,
                    ),
                  ),
                ),
              ),
            ),
          );
        },
      );
    },
  );

  Widget _dragWidget({
    required _ShelfDrag data,
    required Widget child,
    required Widget feedback,
    Widget? faded,
    DragAnchorStrategy? anchor,
  }) {
    Offset captureAnchor(
      Draggable<Object> draggable,
      BuildContext context,
      Offset position,
    ) {
      final offset = (anchor ?? childDragAnchorStrategy)(
        draggable,
        context,
        position,
      );
      // The avatar performs its first target hit-test before onDragStarted.
      // Reserve ownership now so the source shelf accepts that first entry.
      _dragging = data;
      if (data.book != null) {
        _dragAnchor = offset;
        _grabFraction = Offset(
          (offset.dx / data.size.width).clamp(0, 1).toDouble(),
          (offset.dy / data.size.height).clamp(0, 1).toDouble(),
        );
      }
      return offset;
    }

    final liveFeedback = data.book == null ? feedback : _liveBookFeedback(data);
    final key = ValueKey(
      data.book == null
          ? 'series-handle-${data.series!.id}'
          : 'physical-book-${data.book!.book.id}',
    );
    if (_touch) {
      return LongPressDraggable<_ShelfDrag>(
        key: key,
        data: data,
        maxSimultaneousDrags: widget.enabled ? 1 : 0,
        dragAnchorStrategy: captureAnchor,
        onDragStarted: () => _beginDrag(data),
        onDragUpdate: _updateDrag,
        onDragEnd: (_) => _endDrag(),
        onDraggableCanceled: (_, _) => _endDrag(),
        feedback: liveFeedback,
        childWhenDragging: faded,
        child: child,
      );
    }
    return Draggable<_ShelfDrag>(
      key: key,
      data: data,
      maxSimultaneousDrags: widget.enabled ? 1 : 0,
      allowedButtonsFilter: (buttons) => buttons == 1,
      dragAnchorStrategy: captureAnchor,
      onDragStarted: () => _beginDrag(data),
      onDragUpdate: _updateDrag,
      onDragEnd: (_) => _endDrag(),
      onDraggableCanceled: (_, _) => _endDrag(),
      feedback: liveFeedback,
      childWhenDragging: faded,
      child: child,
    );
  }
}

String _poseName(BookPose pose) => switch (pose) {
  BookPose.upright => '竖放',
  BookPose.flat => '平放',
  BookPose.leanLeft => '左斜',
  BookPose.leanRight => '右斜',
};

class _Spine extends StatefulWidget {
  const _Spine({
    required this.book,
    required this.pose,
    required this.spineFile,
    required this.enabled,
    required this.onOpen,
    required this.onMenu,
  });
  final ShelfBook book;
  final BookPose pose;
  final File? spineFile;
  final bool enabled;
  final VoidCallback onOpen;
  final ValueChanged<Offset> onMenu;

  @override
  State<_Spine> createState() => _SpineState();
}

class _SpineState extends State<_Spine> {
  bool _hover = false, _focused = false;
  Offset _anchor() {
    final box = context.findRenderObject();
    return box is RenderBox
        ? box.localToGlobal(Offset(box.size.width, box.size.height / 2))
        : Offset.zero;
  }

  @override
  Widget build(BuildContext context) {
    final flat = widget.pose == BookPose.flat;
    final binding = BookBinding.forId(widget.book.book.id);
    final color = binding.cloth, foreground = binding.ink;
    final title = widget.book.book.title;
    final short =
        title.characters.take(6).join('\n') +
        (title.characters.length > 6 ? '\n⋯' : '');
    final readable = widget.book.book.state == 'ready';
    final text = WindowAppearance.of(context).foreground(foreground);
    final artwork = widget.spineFile;
    final titleText = Text(
      flat ? title : short,
      maxLines: flat ? 1 : 7,
      overflow: TextOverflow.ellipsis,
      textAlign: flat ? TextAlign.left : TextAlign.center,
      style: TextStyle(
        fontFamily: 'SimSun',
        fontFamilyFallback: const ['Noto Serif CJK SC', 'serif'],
        fontSize: flat ? 14 : 15,
        height: 1.1,
        fontWeight: FontWeight.w500,
        letterSpacing: flat ? 1 : 0,
        color: text,
        backgroundColor: artwork == null ? null : color.withValues(alpha: .86),
        shadows: [
          Shadow(
            color: WindowAppearance.of(context)
                .foreground(const Color(0x22000000)),
            offset: const Offset(0, 1),
          ),
        ],
      ),
    );
    final menu = SizedBox(
      width: flat ? 32 : 36,
      height: flat ? 40 : 29,
      child: IconButton(
        tooltip: '管理《$title》',
        onPressed: widget.enabled ? () => widget.onMenu(_anchor()) : null,
        padding: EdgeInsets.zero,
        constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
        icon: AnimatedOpacity(
          opacity: _hover || _focused ? 1 : 0,
          alwaysIncludeSemantics: true,
          duration: MediaQuery.disableAnimationsOf(context)
              ? Duration.zero
              : const Duration(milliseconds: 100),
          child: Icon(Icons.more_horiz, size: 16, color: text),
        ),
      ),
    );
    return Tooltip(
      message:
          '$title${widget.book.author.isEmpty ? '' : ' · ${widget.book.author}'} · ${_poseName(widget.pose)}',
      child: FocusableActionDetector(
        onShowFocusHighlight: (value) => setState(() => _focused = value),
        shortcuts: const {
          SingleActivator(LogicalKeyboardKey.enter): ActivateIntent(),
          SingleActivator(LogicalKeyboardKey.space): ActivateIntent(),
          SingleActivator(LogicalKeyboardKey.f10, shift: true):
              _BookMenuIntent(),
          SingleActivator(LogicalKeyboardKey.contextMenu): _BookMenuIntent(),
        },
        actions: {
          ActivateIntent: CallbackAction<ActivateIntent>(
            onInvoke: (_) {
              if (widget.enabled && readable) widget.onOpen();
              return null;
            },
          ),
          _BookMenuIntent: CallbackAction<_BookMenuIntent>(
            onInvoke: (_) {
              if (widget.enabled) widget.onMenu(_anchor());
              return null;
            },
          ),
        },
        child: MouseRegion(
          cursor: widget.enabled
              ? SystemMouseCursors.grab
              : SystemMouseCursors.basic,
          onEnter: (_) => setState(() => _hover = true),
          onExit: (_) => setState(() => _hover = false),
          child: Semantics(
            label: '$title，${_poseName(widget.pose)}',
            button: true,
            enabled: widget.enabled,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: widget.enabled && readable ? widget.onOpen : null,
              onSecondaryTapDown: widget.enabled
                  ? (d) => widget.onMenu(d.globalPosition)
                  : null,
              child: AnimatedContainer(
                duration: MediaQuery.disableAnimationsOf(context)
                    ? Duration.zero
                    : const Duration(milliseconds: 140),
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(
                    widget.pose == BookPose.leanLeft ||
                            widget.pose == BookPose.leanRight
                        ? 0
                        : 2,
                  ),
                  gradient: LinearGradient(
                    colors: [
                      Color.lerp(color, Colors.white, .13)!,
                      color,
                      Color.lerp(color, Colors.black, .16)!,
                    ],
                    stops: const [0, .3, 1],
                  ),
                  border: Border.all(
                    color: _focused
                        ? Theme.of(context).colorScheme.primary
                        : _hover
                        ? foreground.withValues(alpha: .8)
                        : Colors.black.withValues(alpha: .12),
                    width: _focused ? 2 : .5,
                  ),
                  boxShadow: [
                    BoxShadow(
                      color: Colors.black.withValues(alpha: _hover ? .30 : .22),
                      blurRadius: _hover ? 5 : 3,
                      offset: const Offset(2, 0),
                    ),
                  ],
                ),
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(
                    widget.pose == BookPose.leanLeft ||
                            widget.pose == BookPose.leanRight
                        ? 0
                        : 2,
                  ),
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      CustomPaint(
                        painter: BookClothPainter(
                          color: color,
                          horizontal: flat,
                          seed: widget.book.book.id,
                        ),
                      ),
                      if (artwork != null)
                        RotatedBox(
                          quarterTurns: flat ? 1 : 0,
                          child: Image.file(
                            artwork,
                            fit: BoxFit.cover,
                            cacheWidth: 128,
                            errorBuilder: (_, _, _) => const SizedBox.shrink(),
                          ),
                        ),
                      if (artwork != null)
                        ColoredBox(color: color.withValues(alpha: .30)),
                      if (flat) ...[
                        Positioned(
                          left: 0,
                          right: 0,
                          top: 0,
                          height: 3,
                          child: ColoredBox(
                            color: Color.lerp(color, Colors.white, .22)!,
                          ),
                        ),
                        Positioned(
                          left: 11,
                          right: 3,
                          bottom: 3,
                          height: 7,
                          child: CustomPaint(
                            painter: BookClothPainter(
                              color: const Color(0xffd6cdb6),
                              horizontal: true,
                              seed: widget.book.book.id,
                              paper: true,
                            ),
                          ),
                        ),
                        Positioned(
                          left: 0,
                          right: 0,
                          bottom: 0,
                          height: 3,
                          child: ColoredBox(
                            color: Color.lerp(color, Colors.black, .32)!,
                          ),
                        ),
                      ] else ...[
                        Positioned(
                          left: 3,
                          top: 0,
                          bottom: 0,
                          width: 1,
                          child: ColoredBox(
                            color: Colors.white.withValues(alpha: .16),
                          ),
                        ),
                        Positioned(
                          right: 2,
                          top: 0,
                          bottom: 0,
                          width: 2,
                          child: ColoredBox(
                            color: Colors.black.withValues(alpha: .17),
                          ),
                        ),
                        Positioned(
                          left: 6,
                          right: 6,
                          top: 28,
                          height: 1,
                          child: ColoredBox(
                            color: text.withValues(
                              alpha: artwork == null ? .26 : .12,
                            ),
                          ),
                        ),
                        Positioned(
                          left: 6,
                          right: 6,
                          bottom: 26,
                          height: 1,
                          child: ColoredBox(
                            color: text.withValues(
                              alpha: artwork == null ? .26 : .12,
                            ),
                          ),
                        ),
                      ],
                      if (flat)
                        Row(
                          children: [
                            const SizedBox(width: 10),
                            Expanded(child: titleText),
                            menu,
                          ],
                        )
                      else
                        Column(
                          children: [
                            menu,
                            Expanded(
                              child: Padding(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 5,
                                  vertical: 5,
                                ),
                                child: Center(
                                  child: FittedBox(
                                    fit: BoxFit.scaleDown,
                                    child: titleText,
                                  ),
                                ),
                              ),
                            ),
                            if (widget.book.author.isNotEmpty)
                              Padding(
                                padding: const EdgeInsets.fromLTRB(3, 3, 3, 7),
                                child: Text(
                                  widget.book.author,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 10,
                                    color: text.withValues(alpha: text.a * .8),
                                  ),
                                ),
                              ),
                            Container(
                              height: 1,
                              margin: const EdgeInsets.symmetric(horizontal: 5),
                              color: text.withValues(alpha: .35),
                            ),
                            const SizedBox(height: 10),
                          ],
                        ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _BookMenuIntent extends Intent {
  const _BookMenuIntent();
}
