// Diagnostic-only entry. The packaging script requires lib/main.dart.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/gestures.dart';
import 'package:crypto/crypto.dart';

import 'data/book_import.dart';
import 'core/source_fingerprint.dart';
import 'data/comic_options.dart';
import 'data/reader_store.dart';
import 'data/shelf_repository.dart';
import 'main.dart' as app;
import 'ui/comic_surface.dart';
import 'ui/comic_images.dart';

class _ProbeBinding extends WidgetsFlutterBinding {
  final _clock = Stopwatch()..start();
  @override
  void handleBeginFrame(Duration? rawTimeStamp) =>
      super.handleBeginFrame(_clock.elapsed);
}

Future<void> main(List<String> args) async {
  _ProbeBinding();
  PaintingBinding.instance.imageCache.maximumSizeBytes = 32 * 1024 * 1024;
  final root = Directory(
    args.singleWhere((v) => v.startsWith('--library=')).substring(10),
  );
  final marker = jsonDecode(
    await File('${root.path}/comic-probe-input.json').readAsString(),
  ) as Map;
  if (marker['synthetic'] != true ||
      marker['realRequests'] != 0 ||
      marker['cycles'] != 30 ||
      marker['workflowVersion'] != 2 ||
      await File('${root.path}/report.json').exists() ||
      await File('${root.path}/reader.sqlite').exists()) {
    throw StateError(
      'A fresh, explicitly marked synthetic probe directory is required',
    );
  }
  final store = ReaderStore(File('${root.path}/reader.sqlite'));
  final library = Directory('${root.path}/originals');
  final probe = _Probe(root);
  var requests = 0;
  final errors = <String>[];
  FlutterError.onError = (details) {
    errors.add(details.exceptionAsString());
    FlutterError.presentError(details);
  };
  try {
    void mountShelf(String revision) => runApp(
      app.BanduApp(
        key: ValueKey(revision),
        store: store,
        library: library,
        container: root,
        requestFactory: () {
          requests++;
          throw StateError('Network disabled');
        },
      ),
    );
    mountShelf('empty-baseline');
    await probe.wait((w) => w is Text && w.data == '没有符合条件的书籍，可导入一本书。');
    await probe.sample('shelf-baseline', {
      'books': (await store.books()).length,
    });
    for (final input in marker['books'] as List) {
      final item = input as Map;
      await _cancelImport(probe, store, library, item, 'cbz');
      await probe.sample('import-resume-${(await store.books()).length + 1}', {
        'sourceBytes': item['bytes'] as int,
      });
      final path = item['path'] as String;
      final result = await BookImportJob(
        store,
        library,
      ).run('${item['name']}.cbz', File(path).openRead());
      if (result.status != BookImportStatus.imported) {
        throw StateError(result.error);
      }
      final books = await store.books();
      final book = books.singleWhere((b) => b.id == result.bookId);
      if (book.units != item['pages']) {
        throw StateError('Unexpected page count');
      }
      await probe.sample('import-${book.id}', {
        'pages': book.units,
        'bytes': await File(book.path).length(),
      });
    }
    mountShelf('imports-completed');
    await probe.wait(
      (w) => w is InkWell && w.key == const ValueKey('shelf-open-1'),
    );
    await probe.sample('shelf-start', {});
    for (var cycle = 0; cycle < 30; cycle++) {
      final id = cycle % 2 + 1;
      final mode = marker['alternateModes'] == true
          ? const ['paged', 'scroll', 'spread'][(cycle ~/ 2) % 3]
          : 'paged';
      await ShelfRepository(store, root).saveComicReading(
        id,
        ComicReadingOptions(
          mode: mode,
          fit: mode == 'scroll' ? 'width' : 'page',
        ),
      );
      final tile = await probe.wait(
        (w) => w is InkWell && w.key == ValueKey('shelf-open-$id'),
      );
      (tile.widget as InkWell).onTap!();
      final surface = await probe.wait((w) => w is ComicSurface);
      final comic = surface.widget as ComicSurface;
      if (comic.options.mode != mode || comic.book.id != id) {
        throw StateError('Comic reading mode/book was not applied');
      }
      await probe.decodedPage(comic.position.page);
      await probe.frames(const Duration(seconds: 1));
      await probe.sample('reader-$cycle', {
        'cycle': cycle,
        'book': id,
        'readingMode': mode,
      });
      await probe.zoomPan(cycle, id, mode);
      if (mode == 'scroll' && cycle < 4) {
        final current =
            (await probe.wait((w) => w is ComicSurface)).widget as ComicSurface;
        current.onJump(8);
        await probe.decodedPage(8);
        await probe.frames(const Duration(milliseconds: 200));
        final scrollElement = await probe.wait(
          (w) =>
              w is CustomScrollView && w.key == const ValueKey('comic-scroll'),
        );
        final scroll = (scrollElement.widget as CustomScrollView).controller!;
        for (var step = 0; step <= 24; step++) {
          if (step > 0) {
            final distance = scroll.position.viewportDimension * .4;
            scroll.jumpTo(
              (scroll.offset + distance).clamp(
                scroll.position.minScrollExtent,
                scroll.position.maxScrollExtent,
              ),
            );
          }
          await probe.frames(const Duration(milliseconds: 150));
          await probe.visibleDecoded();
          await probe.sample('continuous-$id-$step', {
            'book': id,
            'cycle': cycle,
            'step': step,
            'readingMode': mode,
            'scrollPixels': scroll.offset,
            'scrollViewport': scroll.position.viewportDimension,
          });
        }
      }
      for (final percent in [.5, .99]) {
        final current =
            (await probe.wait((w) => w is ComicSurface)).widget as ComicSurface;
        final page = (current.book.units * percent).floor();
        current.onJump(page);
        await probe.decodedPage(page);
        await probe.frames(const Duration(milliseconds: 450));
        await probe.sample('jump-$cycle-$percent', {
          'cycle': cycle,
          'book': id,
          'page': page,
          'readingMode': mode,
        });
      }
      final back = await probe.wait(
        (w) => w is IconButton && w.tooltip == '返回书架',
      );
      (back.widget as IconButton).onPressed!();
      await probe.wait(
        (w) => w is InkWell && w.key == ValueKey('shelf-open-$id'),
      );
      await waitForComicImages();
      await probe.frames(const Duration(milliseconds: 750));
      if (probe.elements().any((e) => e.widget is ComicSurface)) {
        throw StateError('Comic reader leaked after closing');
      }
      await probe.sample('closed-$cycle', {
        'cycle': cycle,
        'book': id,
        'savedAnchor': (await ShelfRepository(store, root).comicPosition(
          id,
          (marker['books'] as List)[id - 1]['pages'] as int,
        )).toJson(),
      });
    }
    await probe.frames(const Duration(seconds: 10));
    await probe.sample('shelf-idle', {});
    runApp(const SizedBox.shrink());
    await probe.frames(const Duration(milliseconds: 300));
    await waitForComicImages();
    await store.close();
    final closedDatabaseSha256 =
        (await sha256.bind(File('${root.path}/reader.sqlite').openRead()).first)
            .toString();
    await probe.sample('library-closed', {
      'databaseSha256': closedDatabaseSha256,
      'databaseBytes': await File('${root.path}/reader.sqlite').length(),
    });
    if (requests != 0 || errors.isNotEmpty) {
      throw StateError('Unexpected request or framework error: $errors');
    }
    await File('${root.path}/report.json').writeAsString(
      const JsonEncoder.withIndent('  ').convert({
        'verified': true,
        'synthetic': true,
        'requests': requests,
        'cycles': 30,
        'cyclesPerBook': 15,
        'workflowVersion': 2,
        'alternateModes': marker['alternateModes'] == true,
        'modeSchedule': const ['paged', 'scroll', 'spread'],
        'mode': 'Complete BanduApp, Windows Release, hidden warm-up frames, callback navigation plus synthetic pointer pinch/pan through production hit testing; real JPEG decoding',
        'imageCacheLimitMiB': 32,
        'libraryClosedBeforeReport': true,
        'closedDatabaseSha256': closedDatabaseSha256,
        'screenshotsCaptured': false,
        'peakRssMiB': ProcessInfo.maxRss / 1048576,
        'phases': probe.phases,
        'limits': 'Not foreground FPS, gesture timing, integrated GPU or Android PSS validation. No forced GC or diagnostic cache clearing. Normal production ComicImageCache.close clears the Flutter image cache on reader disposal.',
      }),
    );
  } catch (e, st) {
    await File('${root.path}/error.txt').writeAsString('$e\n$st');
  } finally {
    runApp(const SizedBox.shrink());
    await probe.frames(const Duration(milliseconds: 200));
    await waitForComicImages();
    await store.close();
  }
}

Future<void> _cancelImport(
  _Probe probe,
  ReaderStore store,
  Directory library,
  Map item,
  String kind,
) async {
  final beforeBooks = (await store.books()).map((b) => b.id).toList();
  Future<List<Map<String, Object>>> originals() async {
    if (!await library.exists()) return [];
    final files = await library
        .list(followLinks: false)
        .where((e) => e is File)
        .cast<File>()
        .toList();
    files.sort((a, b) => a.path.compareTo(b.path));
    return [
      for (final file in files)
        {'path': file.path, 'bytes': await file.length()},
    ];
  }

  final beforeFiles = await originals();
  final sequence = beforeBooks.length + 1;
  final job = BookImportJob(store, library);
  var copied = 0, chunks = 0;
  var copiedPrefix = '';
  final prefixBuilder = SourceFingerprintBuilder();
  Stream<List<int>> source() async* {
    await for (final chunk in File(item['path'] as String).openRead()) {
      yield chunk;
      copied += chunk.length;
      chunks++;
      prefixBuilder.add(chunk);
      if (copied >= 8 * 1024 * 1024) {
        final partial = (await originals())
            .where(
              (file) => !beforeFiles.any(
                (previous) => previous['path'] == file['path'],
              ),
            )
            .single;
        copiedPrefix = prefixBuilder.finish().sha256;
        final stagedPrefix =
            (await sha256
                    .bind(File(partial['path'] as String).openRead(0, copied))
                    .first)
                .toString();
        if (stagedPrefix != copiedPrefix) {
          throw StateError(
            'Staged import prefix differs from consumed source chunks',
          );
        }
        await probe.sample('import-cancel-request-$sequence', {
          'sequence': sequence,
          'sourceBytesRead': copied,
          'sourceChunks': chunks,
          'copiedSourcePrefixSha256': copiedPrefix,
          'stagedPrefixSha256': stagedPrefix,
          'sourceBytes': item['bytes'] as int,
          'stagedFiles': await originals(),
          'existingBooks': beforeBooks,
        });
        job.cancel();
        break;
      }
    }
  }

  await probe.sample('import-start-$sequence', {
    'sequence': sequence,
    'sourceBytes': item['bytes'] as int,
    'existingBooks': beforeBooks,
  });
  final result = await job.run('${item['name']}.$kind', source());
  final afterBooks = (await store.books()).map((b) => b.id).toList();
  final afterFiles = await originals();
  if (result.status != BookImportStatus.paused ||
      result.bookId != null ||
      jsonEncode(beforeBooks) != jsonEncode(afterBooks) ||
      jsonEncode(beforeFiles) != jsonEncode(afterFiles) ||
      copied < 8 * 1024 * 1024) {
    throw StateError(
      'Canceled import changed the existing library or leaked a staged original',
    );
  }
  final evidence = Directory('${probe.root.path}/evidence');
  await evidence.create(recursive: true);
  await store.customStatement('VACUUM INTO ?', [
    '${evidence.path}/import-cancelled-$sequence.sqlite',
  ]);
  await probe.sample('import-cancelled-$sequence', {
    'sequence': sequence,
    'sourceBytesRead': copied,
    'sourceChunks': chunks,
    'copiedSourcePrefixSha256': copiedPrefix,
    'status': result.status.name,
    'booksBefore': beforeBooks,
    'booksAfter': afterBooks,
    'filesBefore': beforeFiles,
    'filesAfter': afterFiles,
    'snapshot': 'evidence/import-cancelled-$sequence.sqlite',
  });
}

class _Probe {
  _Probe(this.root);
  final Directory root;
  final watch = Stopwatch()..start();
  final phases = <Map<String, Object>>[];
  int _pointer = 30000;
  List<Element> elements() {
    final result = <Element>[];
    void visit(Element e) {
      result.add(e);
      e.visitChildren(visit);
    }

    final element = WidgetsBinding.instance.rootElement;
    if (element != null) visit(element);
    return result;
  }

  Future<void> frames(Duration duration) async {
    final end = watch.elapsed + duration;
    do {
      WidgetsBinding.instance.scheduleWarmUpFrame();
      await WidgetsBinding.instance.endOfFrame.timeout(
        const Duration(seconds: 10),
      );
      await Future<void>.delayed(const Duration(milliseconds: 25));
    } while (watch.elapsed < end);
  }

  Future<Element> wait(bool Function(Widget) predicate) async {
    final end = watch.elapsed + const Duration(seconds: 40);
    while (watch.elapsed < end) {
      for (final e in elements()) {
        if (predicate(e.widget)) return e;
      }
      await frames(const Duration(milliseconds: 100));
    }
    throw StateError('Widget missing at ${phases.lastOrNull}');
  }

  Future<void> decodedPage(int page, {bool zoom = false}) async {
    final end = watch.elapsed + const Duration(seconds: 40);
    while (watch.elapsed < end) {
      final picture = elements()
          .where(
            (e) =>
                e.widget is Image &&
                e.widget.key ==
                    (zoom
                        ? const ValueKey('comic-zoom-image')
                        : ValueKey('comic-image-$page')),
          )
          .firstOrNull;
      var decoded = false;
      void inspect(Element element) {
        if (element.widget case RawImage(image: final image?)) {
          decoded = image.width > 0 && image.height > 0;
        }
        element.visitChildren(inspect);
      }

      if (picture != null) inspect(picture);
      if (decoded) return;
      await frames(const Duration(milliseconds: 100));
    }
    throw StateError('Comic page $page did not decode');
  }

  List<Map<String, Object>> visiblePages() {
    final surface = elements()
        .where((e) => e.widget is ComicSurface)
        .firstOrNull;
    final viewport = surface?.findRenderObject();
    if (viewport is! RenderBox || !viewport.hasSize) return [];
    final origin = viewport.localToGlobal(Offset.zero);
    final viewportRect = origin & viewport.size;
    final result = <Map<String, Object>>[];
    for (final element in elements()) {
      final key = element.widget.key;
      if (key is! ValueKey<String> || !key.value.startsWith('comic-page-')) {
        continue;
      }
      final page = int.tryParse(key.value.substring('comic-page-'.length));
      final box = element.findRenderObject();
      if (page == null || box is! RenderBox || !box.hasSize) continue;
      final rect = box.localToGlobal(Offset.zero) & box.size;
      if (!rect.overlaps(viewportRect)) continue;
      var width = 0, height = 0;
      void inspect(Element node) {
        if (node.widget case RawImage(image: final image?)) {
          width = image.width;
          height = image.height;
        }
        node.visitChildren(inspect);
      }

      inspect(element);
      result.add({
        'page': page,
        'top': rect.top - origin.dy,
        'height': rect.height,
        'left': rect.left - origin.dx,
        'width': rect.width,
        'decodedWidth': width,
        'decodedHeight': height,
      });
    }
    result.sort((a, b) => (a['top'] as double).compareTo(b['top'] as double));
    return result;
  }

  Future<void> visibleDecoded() async {
    final end = watch.elapsed + const Duration(seconds: 40);
    while (watch.elapsed < end) {
      final visible = visiblePages();
      if (visible.isNotEmpty &&
          visible.every(
            (p) =>
                (p['decodedWidth'] as int) > 0 &&
                (p['decodedHeight'] as int) > 0,
          )) {
        return;
      }
      await frames(const Duration(milliseconds: 100));
    }
    throw StateError('Continuously visible comic pages did not decode');
  }

  Matrix4 transform(Element viewer) {
    Transform? result;
    void visit(Element e) {
      if (result != null) return;
      if (e.widget is Transform) {
        result = e.widget as Transform;
        return;
      }
      e.visitChildren(visit);
    }

    visit(viewer);
    if (result == null) {
      throw StateError('InteractiveViewer render transform missing');
    }
    return Matrix4.copy(result!.transform);
  }

  Future<void> gesture(
    Element viewer, {
    required double fromSpan,
    required double toSpan,
    Offset shift = Offset.zero,
  }) async {
    final box = viewer.findRenderObject() as RenderBox;
    final center = box.localToGlobal(box.size.center(Offset.zero));
    final first = ++_pointer, second = ++_pointer;
    var a = center - Offset(fromSpan, 0), b = center + Offset(fromSpan, 0);
    void down(int pointer, Offset point) =>
        GestureBinding.instance.handlePointerEvent(
          PointerDownEvent(
            pointer: pointer,
            position: point,
            kind: PointerDeviceKind.touch,
            timeStamp: watch.elapsed,
          ),
        );
    down(first, a);
    down(second, b);
    await frames(const Duration(milliseconds: 50));
    for (var step = 1; step <= 8; step++) {
      final t = step / 8, span = fromSpan + (toSpan - fromSpan) * t;
      final nextA = center + shift * t - Offset(span, 0),
          nextB = center + shift * t + Offset(span, 0);
      GestureBinding.instance.handlePointerEvent(
        PointerMoveEvent(
          pointer: first,
          position: nextA,
          delta: nextA - a,
          kind: PointerDeviceKind.touch,
          timeStamp: watch.elapsed,
        ),
      );
      GestureBinding.instance.handlePointerEvent(
        PointerMoveEvent(
          pointer: second,
          position: nextB,
          delta: nextB - b,
          kind: PointerDeviceKind.touch,
          timeStamp: watch.elapsed,
        ),
      );
      a = nextA;
      b = nextB;
      await frames(const Duration(milliseconds: 45));
    }
    // Stop moving before release so a fling cannot obscure the measured pan.
    await frames(const Duration(milliseconds: 250));
    GestureBinding.instance.handlePointerEvent(
      PointerUpEvent(
        pointer: first,
        position: a,
        kind: PointerDeviceKind.touch,
        timeStamp: watch.elapsed,
      ),
    );
    GestureBinding.instance.handlePointerEvent(
      PointerUpEvent(
        pointer: second,
        position: b,
        kind: PointerDeviceKind.touch,
        timeStamp: watch.elapsed,
      ),
    );
    await frames(const Duration(milliseconds: 150));
  }

  Future<void> zoomPan(int cycle, int book, String mode) async {
    final fields = <String, Object>{
      'cycle': cycle,
      'book': book,
      'readingMode': mode,
    };
    final sourceBefore = visiblePages();
    int? zoomCloseRequestMs, zoomCloseCompletedMs;
    if (mode == 'scroll') {
      final page = sourceBefore.first['page'] as int;
      final pageElement = await wait(
        (w) => w.key == ValueKey('comic-page-$page'),
      );
      GestureDetector? opener;
      void visit(Element e) {
        if (e.widget is GestureDetector &&
            (e.widget as GestureDetector).onDoubleTap != null) {
          opener ??= e.widget as GestureDetector;
        }
        e.visitChildren(visit);
      }

      visit(pageElement);
      if (opener == null) {
        throw StateError('Production comic zoom entry missing');
      }
      opener!.onDoubleTap!();
      await wait((w) => w.key == const ValueKey('comic-zoom-image'));
      await frames(const Duration(milliseconds: 250));
      await decodedPage(page, zoom: true);
    }
    final viewer = await wait((w) => w is InteractiveViewer);
    final before = transform(viewer);
    await sample('zoom-before-$cycle', {
      ...fields,
      'transform': before.storage.toList(),
      'sourceBefore': sourceBefore,
    });
    await gesture(viewer, fromSpan: 45, toSpan: 90);
    final zoomed = transform(viewer);
    if (zoomed.getMaxScaleOnAxis() < before.getMaxScaleOnAxis() * 1.4) {
      throw StateError(
        'Comic pinch did not change the actual render transform',
      );
    }
    await sample('zoom-after-$cycle', {
      ...fields,
      'transform': zoomed.storage.toList(),
    });
    await gesture(
      viewer,
      fromSpan: 60,
      toSpan: 60,
      shift: const Offset(40, -30),
    );
    final panned = transform(viewer);
    if ((panned.entry(0, 3) - zoomed.entry(0, 3)).abs() +
            (panned.entry(1, 3) - zoomed.entry(1, 3)).abs() <
        8) {
      throw StateError('Comic pan did not move the actual rendered image');
    }
    await sample('pan-after-$cycle', {
      ...fields,
      'transform': panned.storage.toList(),
    });
    if (mode == 'scroll') {
      final close = await wait((w) => w is IconButton && w.tooltip == '关闭放大');
      final route = ModalRoute.of(close);
      if (route == null) {
        throw StateError('Production comic zoom route missing');
      }
      var routeCompleted = false;
      unawaited(route.completed.then<void>((_) => routeCompleted = true));
      final deadline = watch.elapsed + const Duration(seconds: 40);
      zoomCloseRequestMs = watch.elapsedMilliseconds;
      (close.widget as IconButton).onPressed!();
      while (!routeCompleted ||
          elements().any(
            (e) =>
                e.widget.key == const ValueKey('comic-zoom-dialog') ||
                e.widget.key == const ValueKey('comic-zoom-image'),
          )) {
        if (watch.elapsed > deadline) {
          throw StateError(
            'Production comic zoom route did not finish closing',
          );
        }
        await frames(const Duration(milliseconds: 100));
      }
      zoomCloseCompletedMs = watch.elapsedMilliseconds;
    } else {
      await gesture(
        viewer,
        fromSpan: 60,
        toSpan: 60,
        shift: const Offset(-40, 30),
      );
      await gesture(viewer, fromSpan: 90, toSpan: 45);
      final reset = transform(viewer);
      if ((reset.getMaxScaleOnAxis() - before.getMaxScaleOnAxis()).abs() >
              .02 ||
          (reset.entry(0, 3) - before.entry(0, 3)).abs() > 4 ||
          (reset.entry(1, 3) - before.entry(1, 3)).abs() > 4) {
        throw StateError(
          'Comic inverse gestures did not restore the source viewport',
        );
      }
    }
    await frames(const Duration(milliseconds: 200));
    await visibleDecoded();
    final sourceAfter = visiblePages();
    if (sourceBefore.first['page'] != sourceAfter.first['page'] ||
        ((sourceBefore.first['top'] as double) -
                    (sourceAfter.first['top'] as double))
                .abs() >
            4) {
      throw StateError(
        'Closing/resetting zoom changed the comic source anchor',
      );
    }
    await sample('zoom-reset-$cycle', {
      ...fields,
      'sourceBefore': sourceBefore,
      if (mode == 'scroll') 'zoomCloseRequestMs': zoomCloseRequestMs!,
      if (mode == 'scroll') 'zoomCloseCompletedMs': zoomCloseCompletedMs!,
      if (mode != 'scroll') 'transform': transform(viewer).storage.toList(),
    });
  }

  Future<void> sample(String name, Map<String, Object> values) async {
    final mounted = elements();
    final surfaces = mounted.where((e) => e.widget is ComicSurface).toList();
    final box = surfaces.firstOrNull?.findRenderObject();
    final images = mounted
        .where((e) => e.widget is RawImage)
        .map((e) => e.widget as RawImage);
    final pageWidgets = mounted.where((e) {
      final key = e.widget.key;
      return key is ValueKey<String> &&
          key.value.startsWith('comic-page-') &&
          int.tryParse(key.value.substring('comic-page-'.length)) != null;
    }).length;
    final cache = Directory('${root.path}/originals/.bandu-comic-cache');
    final cacheFiles = await cache.exists()
        ? await cache
              .list(recursive: true, followLinks: false)
              .where((e) => e is File)
              .length
        : 0;
    var zoomWidth = 0, zoomHeight = 0;
    void inspectZoom(Element e) {
      if (e.widget case RawImage(image: final image?)) {
        zoomWidth = image.width;
        zoomHeight = image.height;
      }
      e.visitChildren(inspectZoom);
    }

    for (final e in mounted.where(
      (e) => e.widget.key == const ValueKey('comic-zoom-image'),
    )) {
      inspectZoom(e);
    }
    phases.add({
      'name': name,
      'utcMs': DateTime.now().toUtc().millisecondsSinceEpoch,
      'ms': watch.elapsedMilliseconds,
      'rssMiB': ProcessInfo.currentRss / 1048576,
      'peakRssMiB': ProcessInfo.maxRss / 1048576,
      'cachedImages': PaintingBinding.instance.imageCache.currentSize,
      'cachedImageBytes': PaintingBinding.instance.imageCache.currentSizeBytes,
      'liveImages': PaintingBinding.instance.imageCache.liveImageCount,
      'mountedElements': mounted.length,
      'comicSurfaces': surfaces.length,
      'mountedComicPages': pageWidgets,
      'decodedPageImages': images.where((w) => w.image != null).length,
      'viewportHeight': box is RenderBox && box.hasSize ? box.size.height : 0,
      'visibleComicPages': visiblePages(),
      'zoomDialogs': mounted
          .where((e) => e.widget.key == const ValueKey('comic-zoom-dialog'))
          .length,
      'comicCacheFiles': cacheFiles,
      'zoomDecodedWidth': zoomWidth,
      'zoomDecodedHeight': zoomHeight,
      ...values,
    });
    await File('${root.path}/stage.json')
        .writeAsString(jsonEncode(phases.last));
    await File('${root.path}/phases.jsonl')
        .writeAsString('${jsonEncode(phases.last)}\n', mode: FileMode.append);
  }
}
