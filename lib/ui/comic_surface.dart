import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter/rendering.dart' show ScrollCacheExtent;

import '../data/comic_options.dart';
import '../data/reader_store.dart';
import 'comic_images.dart';
import 'reader_stationery.dart';

/// Lazy slivers grow on both sides of the restored page. There is no book-sized
/// image list, and database windows never become user-facing pagination.
class ComicSurface extends StatefulWidget {
  const ComicSurface({
    super.key,
    required this.store,
    required this.book,
    required this.options,
    required this.position,
    required this.onPosition,
    required this.onJump,
  });
  final ReaderStore store;
  final BookEntry book;
  final ComicReadingOptions options;
  final ComicPosition position;
  final ValueChanged<ComicPosition> onPosition;
  final ValueChanged<int> onJump;
  @override
  State<ComicSurface> createState() => _ComicSurfaceState();
}

class _ComicSurfaceState extends State<ComicSurface> {
  late final _cache = ComicImageCache(widget.book.path);
  late int _display = widget.options.displayIndex(
    widget.position.page,
    widget.book.units,
  );
  late final int _origin = _display;
  final _scroll = ScrollController();
  final _center = GlobalKey(), _viewport = GlobalKey();
  final _bodies = <int, GlobalKey>{};
  final _ready = <int>{};
  ComicPosition? _anchor;
  bool _restored = false, _scheduled = false, _adjusting = false;
  double? _width;
  bool get _android => Theme.of(context).platform == TargetPlatform.android;

  @override
  void initState() {
    super.initState();
    _scroll.addListener(_reportLater);
  }

  ComicPosition? _capture() {
    final viewport = _viewport.currentContext?.findRenderObject();
    if (viewport is! RenderBox || !viewport.hasSize) return null;
    final top = viewport.localToGlobal(Offset.zero).dy;
    final indices = _bodies.keys.toList()..sort();
    for (final index in indices) {
      final box = _bodies[index]?.currentContext?.findRenderObject();
      if (box is! RenderBox || !box.hasSize || box.size.height <= 0) continue;
      final y = box.localToGlobal(Offset.zero).dy;
      if (y + box.size.height <= top + .5) continue;
      if (y > top + viewport.size.height) break;
      return ComicPosition(
        widget.options.sourceIndex(index, widget.book.units),
        fraction: ((top - y) / box.size.height).clamp(0, 1),
      );
    }
    return null;
  }

  void _reportLater() {
    if (_scheduled || _adjusting || !_restored || !mounted) return;
    _scheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _scheduled = false;
      if (!mounted || _adjusting) return;
      final anchor = _capture();
      if (anchor != null) {
        _anchor = anchor;
        final display = widget.options.displayIndex(
          anchor.page,
          widget.book.units,
        );
        if (_display != display) setState(() => _display = display);
        widget.onPosition(anchor);
      }
    });
  }

  void _layoutChanging() {
    if (_adjusting || !mounted) return;
    _anchor = _restored ? _capture() ?? _anchor : widget.position;
    _adjusting = true;
    void restore(int attempt) {
      if (!mounted || !_scroll.hasClients) return;
      final anchor = _anchor ?? widget.position;
      final index = widget.options.displayIndex(anchor.page, widget.book.units);
      final box = _bodies[index]?.currentContext?.findRenderObject();
      final viewport = _viewport.currentContext?.findRenderObject();
      if (box is RenderBox && viewport is RenderBox && box.hasSize) {
        final delta =
            box.localToGlobal(Offset(0, box.size.height * anchor.fraction)).dy -
            viewport.localToGlobal(Offset.zero).dy;
        final target = (_scroll.offset + delta).clamp(
          _scroll.position.minScrollExtent,
          _scroll.position.maxScrollExtent,
        );
        if ((target - _scroll.offset).abs() > .5 && attempt < 4) {
          _scroll.jumpTo(target);
          WidgetsBinding.instance.addPostFrameCallback(
            (_) => restore(attempt + 1),
          );
          WidgetsBinding.instance.scheduleFrame();
          return;
        }
        _restored = _ready.contains(index);
      }
      _adjusting = false;
      _reportLater();
    }

    WidgetsBinding.instance.addPostFrameCallback((_) => restore(0));
  }

  Widget _page(int index, {required bool scrolling, required double height}) {
    final ordinal = widget.options.sourceIndex(index, widget.book.units);
    final key = _bodies.putIfAbsent(index, GlobalKey.new);
    return _ComicPage(
      key: ValueKey('comic-page-$ordinal'),
      boxKey: key,
      store: widget.store,
      bookId: widget.book.id,
      ordinal: ordinal,
      cache: _cache,
      fit: scrolling ? 'width' : widget.options.fit,
      scrolling: scrolling,
      height: height,
      android: _android,
      beforeLayout: scrolling ? _layoutChanging : () {},
      onReady: () => _ready.add(index),
      onMount: () => _cache.keep(
        _bodies.keys
            .map((i) => widget.options.sourceIndex(i, widget.book.units))
            .toSet(),
      ),
      onUnmount: () {
        _bodies.remove(index);
        _ready.remove(index);
        _cache.keep(
          _bodies.keys
              .map((i) => widget.options.sourceIndex(i, widget.book.units))
              .toSet(),
        );
      },
    );
  }

  int _spreadStart(int index) {
    if (widget.options.coverSingle) {
      return index == 0 ? 0 : 1 + (index - 1) ~/ 2 * 2;
    }
    return index ~/ 2 * 2;
  }

  void _turn(int delta, {required bool spread}) {
    var next = _display + delta;
    if (spread) {
      final first = _spreadStart(_display);
      next = delta > 0
          ? first + (first == 0 && widget.options.coverSingle ? 1 : 2)
          : _spreadStart(math.max(0, first - 1));
    }
    next = next.clamp(0, widget.book.units - 1);
    if (next == _display) return;
    setState(() => _display = next);
    widget.onPosition(
      ComicPosition(widget.options.sourceIndex(next, widget.book.units)),
    );
  }

  Future<void> _jump() async {
    final controller = TextEditingController(text: '${_display + 1}');
    final result = await showDialog<int>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('跳转漫画页'),
        content: TextField(
          controller: controller,
          autofocus: true,
          keyboardType: TextInputType.number,
          inputFormatters: [FilteringTextInputFormatter.digitsOnly],
          decoration: InputDecoration(labelText: '1–${widget.book.units}'),
          onSubmitted: (value) {
            final n = int.tryParse(value);
            if (n != null && n >= 1 && n <= widget.book.units) {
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
              final n = int.tryParse(controller.text);
              if (n != null && n >= 1 && n <= widget.book.units) {
                Navigator.pop(context, n - 1);
              }
            },
            child: const Text('跳转'),
          ),
        ],
      ),
    );
    // Dialog route transitions can still hold the editable widget for a frame.
    WidgetsBinding.instance.addPostFrameCallback((_) => controller.dispose());
    if (!mounted || result == null) return;
    if (widget.options.mode == 'scroll') {
      // A new lazy origin is needed for a distant jump. Parent owns the key.
      widget.onJump(widget.options.sourceIndex(result, widget.book.units));
    } else {
      setState(() => _display = result);
      widget.onPosition(
        ComicPosition(widget.options.sourceIndex(result, widget.book.units)),
      );
    }
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, box) {
      final scrolling = widget.options.mode == 'scroll';
      final spread =
          widget.options.mode == 'spread' &&
          box.maxWidth >= 700 &&
          box.maxWidth > box.maxHeight;
      if (scrolling && _width != box.maxWidth) {
        _layoutChanging();
        _width = box.maxWidth;
      }
      final first = spread ? _spreadStart(_display) : _display;
      final second =
          spread &&
          !(first == 0 && widget.options.coverSingle) &&
          first + 1 < widget.book.units;
      final pages = [first, if (second) first + 1];
      Widget content;
      if (scrolling) {
        content = KeyedSubtree(
          key: _viewport,
          child: NotificationListener<ScrollNotification>(
            onNotification: (n) {
              if (n is ScrollEndNotification) _reportLater();
              return false;
            },
            child: CustomScrollView(
              key: const ValueKey('comic-scroll'),
              controller: _scroll,
              center: _center,
              scrollCacheExtent: const ScrollCacheExtent.pixels(0),
              slivers: [
                SliverList(
                  delegate: SliverChildBuilderDelegate(
                    (context, i) => _page(
                      _origin - i - 1,
                      scrolling: true,
                      height: box.maxHeight,
                    ),
                    childCount: _origin,
                  ),
                ),
                SliverList(
                  key: _center,
                  delegate: SliverChildBuilderDelegate(
                    (context, i) => _page(
                      _origin + i,
                      scrolling: true,
                      height: box.maxHeight,
                    ),
                    childCount: widget.book.units - _origin,
                  ),
                ),
                const SliverToBoxAdapter(
                  child: SizedBox(
                    height: 64,
                    child: Center(child: Text('本书结束')),
                  ),
                ),
              ],
            ),
          ),
        );
      } else {
        content = Row(
          textDirection: widget.options.rtl
              ? TextDirection.rtl
              : TextDirection.ltr,
          children: [
            for (final i in pages)
              Expanded(
                child: _page(
                  i,
                  scrolling: false,
                  height: math.max(1, box.maxHeight - 48),
                ),
              ),
          ],
        );
      }
      return CallbackShortcuts(
        bindings: {
          const SingleActivator(LogicalKeyboardKey.arrowRight): () {
            if (!scrolling) _turn(widget.options.rtl ? -1 : 1, spread: spread);
          },
          const SingleActivator(LogicalKeyboardKey.arrowLeft): () {
            if (!scrolling) _turn(widget.options.rtl ? 1 : -1, spread: spread);
          },
        },
        child: Focus(
          autofocus: true,
          child: Column(
            children: [
              Expanded(
                child: ColoredBox(
                  color: Theme.of(context).colorScheme.surfaceContainerLow,
                  child: content,
                ),
              ),
              SizedBox(
                height: 48,
                child: ReaderFolio(
                  children: [
                    if (!scrolling)
                      IconButton(
                        tooltip: '上一页',
                        onPressed: first == 0
                            ? null
                            : () => _turn(-1, spread: spread),
                        icon: const Icon(Icons.chevron_left),
                      ),
                    Expanded(
                      child: TextButton(
                        key: const ValueKey('comic-page-number'),
                        onPressed: _jump,
                        child: Text('${_display + 1} / ${widget.book.units} 页'),
                      ),
                    ),
                    if (!scrolling)
                      IconButton(
                        tooltip: '下一页',
                        onPressed: pages.last >= widget.book.units - 1
                            ? null
                            : () => _turn(1, spread: spread),
                        icon: const Icon(Icons.chevron_right),
                      ),
                  ],
                ),
              ),
            ],
          ),
        ),
      );
    },
  );

  @override
  void dispose() {
    _scroll.dispose();
    unawaited(_cache.close());
    super.dispose();
  }
}

class _ComicPage extends StatefulWidget {
  const _ComicPage({
    super.key,
    required this.boxKey,
    required this.store,
    required this.bookId,
    required this.ordinal,
    required this.cache,
    required this.fit,
    required this.scrolling,
    required this.height,
    required this.android,
    required this.beforeLayout,
    required this.onReady,
    required this.onMount,
    required this.onUnmount,
  });
  final GlobalKey boxKey;
  final ReaderStore store;
  final int bookId, ordinal;
  final ComicImageCache cache;
  final String fit;
  final bool scrolling, android;
  final double height;
  final VoidCallback beforeLayout, onMount, onUnmount, onReady;
  @override
  State<_ComicPage> createState() => _ComicPageState();
}

class _ComicPageState extends State<_ComicPage> {
  ComicImage? _image;
  String? _error;
  @override
  void initState() {
    super.initState();
    widget.onMount();
    unawaited(_load());
  }

  Future<void> _load({bool retry = false}) async {
    try {
      if (retry) await widget.cache.retry(widget.ordinal);
      final pages = await widget.store.comicPages(
        widget.bookId,
        start: widget.ordinal,
        count: 1,
      );
      if (!mounted) return;
      if (pages.isEmpty || pages.single.ordinal != widget.ordinal) {
        throw StateError('此页索引缺失');
      }
      final image = await widget.cache.load(pages.single);
      if (!mounted) return;
      widget.beforeLayout();
      widget.onReady();
      setState(() {
        _image = image;
        _error = null;
      });
    } catch (error) {
      if (mounted) {
        widget.beforeLayout();
        widget.onReady();
        setState(() => _error = '$error');
      }
    }
  }

  Future<void> _zoom(ComicImage image) => showDialog<void>(
    context: context,
    builder: (context) => Dialog.fullscreen(
      key: const ValueKey('comic-zoom-dialog'),
      child: Scaffold(
        appBar: AppBar(
          title: Text('原图第 ${widget.ordinal + 1} 页'),
          leading: IconButton(
            tooltip: '关闭放大',
            onPressed: () => Navigator.pop(context),
            icon: const Icon(Icons.close),
          ),
        ),
        body: LayoutBuilder(
          builder: (context, box) => InteractiveViewer(
            minScale: 1,
            maxScale: 8,
            child: Center(
              child: Image.file(
                image.file,
                key: const ValueKey('comic-zoom-image'),
                cacheWidth: image.decodeWidth(
                  box.maxWidth,
                  MediaQuery.devicePixelRatioOf(context),
                  android: widget.android,
                  zoom: 2,
                ),
                fit: BoxFit.contain,
                filterQuality: FilterQuality.medium,
                errorBuilder: (_, error, stack) => Text('图片未能显示：$error'),
              ),
            ),
          ),
        ),
      ),
    ),
  );

  @override
  Widget build(BuildContext context) => KeyedSubtree(
    key: widget.boxKey,
    child: LayoutBuilder(
      builder: (context, box) {
        final image = _image;
        if (image == null || _error != null) {
          return SizedBox(
            height: widget.scrolling ? 300 : widget.height,
            child: Center(
              child: _error == null
                  ? const CircularProgressIndicator()
                  : Padding(
                      padding: const EdgeInsets.all(20),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            '第 ${widget.ordinal + 1} 页未能显示\n$_error',
                            maxLines: 4,
                            overflow: TextOverflow.ellipsis,
                          ),
                          TextButton(
                            onPressed: () {
                              setState(() => _error = null);
                              unawaited(_load(retry: true));
                            },
                            child: const Text('重试此页'),
                          ),
                        ],
                      ),
                    ),
            ),
          );
        }
        final width = widget.fit == 'page' && !widget.scrolling
            ? math.min(box.maxWidth, widget.height * image.width / image.height)
            : box.maxWidth;
        final pixels = image.decodeWidth(
          width,
          MediaQuery.devicePixelRatioOf(context),
          android: widget.android,
          zoom: widget.scrolling ? 1 : 2,
        );
        final picture = Image.file(
          image.file,
          key: ValueKey('comic-image-${widget.ordinal}'),
          cacheWidth: pixels,
          width: width,
          height: width * image.height / image.width,
          fit: BoxFit.contain,
          gaplessPlayback: true,
          filterQuality: FilterQuality.medium,
          errorBuilder: (context, error, stack) =>
              Center(child: Text('图片解码失败：$error')),
        );
        if (widget.scrolling) {
          return Tooltip(
            message: '双击放大图片，可缩放拖动',
            child: GestureDetector(
              onDoubleTap: () => _zoom(image),
              child: ConstrainedBox(
                constraints: const BoxConstraints(minHeight: 128),
                child: Align(alignment: Alignment.center, child: picture),
              ),
            ),
          );
        }
        return SizedBox(
          height: widget.height,
          child: InteractiveViewer(
            key: ValueKey('comic-zoom-${widget.ordinal}'),
            minScale: 1,
            maxScale: 8,
            constrained: false,
            boundaryMargin: const EdgeInsets.all(24),
            child: SizedBox(
              width: box.maxWidth,
              height: math.max(
                widget.height,
                width * image.height / image.width,
              ),
              child: Align(alignment: Alignment.topCenter, child: picture),
            ),
          ),
        );
      },
    ),
  );
  @override
  void dispose() {
    widget.onUnmount();
    super.dispose();
  }
}
