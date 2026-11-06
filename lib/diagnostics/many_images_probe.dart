// Owned synthetic workload, excluded from the normal entry.
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;

import '../data/book_import.dart';
import '../data/reader_store.dart';
import '../data/shelf_repository.dart';
import '../ui/continuous_reader.dart';
import '../ui/epub_surface.dart';
import '../ui/shelf_view.dart';

List<Element> _within(Element root, bool Function(Widget) match) {
  final result = <Element>[];
  void visit(Element element) {
    if (match(element.widget)) {
      result.add(element);
    }
    element.visitChildElements(visit);
  }

  visit(root);
  return result;
}

Future<void> runManyImagesProbe({
  required ReaderStore store,
  required Directory root,
  required Future<Element> Function(bool Function(Widget)) wait,
  required Future<void> Function(Duration) frames,
  required Future<void> Function(String) sample,
}) async {
  final source = File('${root.path}/many-images.epub');
  final result = await BookImportJob(
    store,
    Directory('${root.path}/originals'),
  ).run('64张不同图片.epub', source.openRead());
  if (result.status != BookImportStatus.imported || result.bookId == null) {
    throw StateError('Synthetic image import failed: ${result.error}');
  }
  final id = result.bookId!,
      shelf = ShelfRepository(store, root),
      book = (await shelf.byId(id))!.book;
  if (book.units != 0 || (await store.chapters(id)).length != 1) {
    throw StateError('Expected one zero-text image chapter');
  }
  final shelfElement = await wait((w) => w is ShelfView);
  await ((shelfElement as StatefulElement).state as ShelfViewState).refresh();
  final open = await wait(
    (w) => w is InkWell && w.key == ValueKey('shelf-open-$id'),
  );
  (open.widget as InkWell).onTap!();
  final reader = await wait((w) => w is ContinuousReader && w.bookId == id);
  final body = await wait((w) => w is EpubSurface && w.window.bookId == id);
  await sample('many-images-reader-open');
  final view = reader.findRenderObject() as RenderBox;
  final scrollView =
      _within(reader, (w) => w is CustomScrollView).single.widget
          as CustomScrollView;
  final controller = scrollView.controller!;
  var peakCache = 0, peakLive = 0;
  final visited = <String>{};
  for (var cycle = 0; cycle < 2; cycle++) {
    for (var step = 0; step < 64; step++) {
      final index = cycle == 0 ? step : 63 - step;
      final resource =
          'OEBPS/Images/image${index.toString().padLeft(3, '0')}.png';
      final image = _within(
        body,
        (w) => w is EpubImage && w.resource == resource,
      ).single;
      final box = image.findRenderObject() as RenderBox;
      final delta =
          box.localToGlobal(Offset(0, box.size.height * .15)).dy -
          view.localToGlobal(Offset.zero).dy -
          28;
      controller.jumpTo(
        (controller.offset + delta).clamp(
          controller.position.minScrollExtent,
          controller.position.maxScrollExtent,
        ),
      );
      await frames(const Duration(milliseconds: 100));
      final watch = Stopwatch()..start();
      while (_within(image, (w) => w is Image).isEmpty) {
        if (watch.elapsed > const Duration(seconds: 30)) {
          throw StateError('Image did not become visible: $resource');
        }
        await frames(const Duration(milliseconds: 100));
      }
      await frames(const Duration(milliseconds: 180));
      final file = File(
        p.join(
          File(book.path).parent.path,
          '.bandu-epub-cache',
          p.basename(book.path),
          resource,
        ),
      );
      if (!await file.exists()) {
        throw StateError('Image cache not written');
      }
      visited.add(resource);
      final cache = PaintingBinding.instance.imageCache;
      if (cache.currentSizeBytes > peakCache) {
        peakCache = cache.currentSizeBytes;
      }
      if (cache.liveImageCount > peakLive) {
        peakLive = cache.liveImageCount;
      }
      if (cache.currentSizeBytes > 32 * 1024 * 1024) {
        throw StateError('Image cache exceeded configured cap');
      }
      if ((step + 1) % 4 == 0) {
        await sample('many-images-$cycle-$index');
      }
    }
  }
  final back = await wait((w) => w is IconButton && w.tooltip == '返回书架');
  (back.widget as IconButton).onPressed!();
  await wait((w) => w is InkWell && w.key == ValueKey('shelf-open-$id'));
  await waitForEpubImages();
  await sample('many-images-reader-closed');
  if ((await store.readStatistics(id)).units != 0 ||
      (await store.usageTotals()).attempts != 0) {
    throw StateError('Image reading granted text scope or generated paid work');
  }
  await File('${root.path}/many-images-probe.json').writeAsString(
    jsonEncode({
      'verified': true,
      'synthetic': true,
      'realRequests': 0,
      'bookId': id,
      'path': book.path,
      'distinctImages': visited.length,
      'cycles': 2,
      'visits': 128,
      'phaseSampleEveryVisits': 4,
      'peakCacheBytes': peakCache,
      'peakLiveImages': peakLive,
      'visited': visited.toList(),
      'readTextUnits': 0,
      'noForcedGcOrWorkingSetTrimming': true,
    }),
  );
}
