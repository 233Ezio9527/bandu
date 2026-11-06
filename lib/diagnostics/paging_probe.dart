// Synthetic Release workload; never imported by the normal entry.
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';

import '../core/read_scope.dart';
import '../data/reader_experience.dart';
import '../data/reader_store.dart';
import '../data/shelf_repository.dart';
import '../ui/continuous_reader.dart';
import '../ui/epub_surface.dart';
import '../ui/shelf_view.dart';

Future<void> runPagingProbe({
  required ReaderStore store,
  required Directory root,
  required Future<Element> Function(bool Function(Widget)) wait,
  required Future<void> Function(Duration) frames,
  required Future<void> Function(String) sample,
}) async {
  final shelf = ShelfRepository(store, root);
  final book = (await shelf.byId(1))!.book;
  if (book.units != 20000000 ||
      (await shelf.page()).total != 1 ||
      (await store.chapters(1)).length != 1) {
    throw StateError('One trusted 20M-unit chapter required');
  }
  await shelf.saveExperience(1, const ReaderExperience(readingMode: 'paged'));
  await wait((w) => w is ShelfView);
  await sample('paging-shelf-start');
  final open = await wait(
    (w) => w is InkWell && w.key == const ValueKey('shelf-open-1'),
  );
  (open.widget as InkWell).onTap!();
  var reader = await wait((w) => w is ContinuousReader && w.bookId == 1);
  var peakSurfaces = 0;
  final positions = <Map<String, Object?>>[];
  final covered = <SourceRange>[];
  List<Element> within(bool Function(Widget) predicate) {
    final result = <Element>[];
    void visit(Element e) {
      if (predicate(e.widget)) result.add(e);
      e.visitChildElements(visit);
    }

    visit(reader);
    return result;
  }

  int capture() {
    final clip = within((w) => w is ClipRect && w.clipper != null).first;
    final box = clip.findRenderObject() as RenderBox;
    final local = (clip.widget as ClipRect).clipper!.getClip(box.size);
    final rect = local.shift(box.localToGlobal(Offset.zero));
    final surfaces = within((w) => w is EpubSurface);
    if (surfaces.length > peakSurfaces) peakSurfaces = surfaces.length;
    if (surfaces.length > 8) {
      throw StateError('Unbounded mounted source windows');
    }
    final ranges = <SourceRange>[];
    for (final e in surfaces) {
      ranges.addAll(
        ((e as StatefulElement).state as EpubSurfaceState).visibleRanges(rect),
      );
    }
    ranges.sort((a, b) => a.start.compareTo(b.start));
    if (ranges.isEmpty) {
      final scroll =
          within((w) => w is CustomScrollView).single.widget
              as CustomScrollView;
      throw StateError(
        'Page has no visible source: pixels=${scroll.controller!.offset} rect=$rect windows=${surfaces.map((e) => (e.widget as EpubSurface).window.start).toList()} completed=${positions.length}',
      );
    }
    covered.addAll(ranges);
    return ranges.first.start;
  }

  await wait(
    (w) =>
        w is IconButton &&
        w.key == const ValueKey('reader-page-next') &&
        w.onPressed != null,
  );
  await sample('paging-reader-start');
  var previous = capture();
  final initial = previous;
  for (final direction in [1, -1]) {
    final count = direction > 0 ? 160 : 96;
    for (var step = 0; step < count; step++) {
      final key = ValueKey(
        direction > 0 ? 'reader-page-next' : 'reader-page-prev',
      );
      final button = await wait(
        (w) => w is IconButton && w.key == key && w.onPressed != null,
      );
      (button.widget as IconButton).onPressed!();
      await frames(const Duration(milliseconds: 80));
      await wait((w) => w is IconButton && w.key == key && w.onPressed != null);
      final current = capture();
      if (direction > 0 ? current <= previous : current >= previous) {
        throw StateError(
          'Page made no canonical progress: $direction $step $previous $current',
        );
      }
      positions.add({'direction': direction, 'step': step, 'start': current});
      previous = current;
      if (step % 16 == 15) {
        await sample(
          'paging-${direction > 0 ? 'forward' : 'back'}-${step + 1}',
        );
      }
    }
  }
  // Forward traversal must not skip any non-whitespace source, including the
  // joins between independently loaded database groups.
  covered.sort((a, b) => a.start.compareTo(b.start));
  var end = initial;
  for (final range in covered) {
    if (range.start > end &&
        (await store.selection(1, end, range.start)).text.trim().isNotEmpty) {
      throw StateError('Uncovered source interval $end..${range.start}');
    }
    if (range.end > end) end = range.end;
  }
  final beforeClose = previous;
  final back = await wait((w) => w is IconButton && w.tooltip == '返回书架');
  (back.widget as IconButton).onPressed!();
  await wait((w) => w is ShelfView);
  await sample('paging-closed');
  final reopen = await wait(
    (w) => w is InkWell && w.key == const ValueKey('shelf-open-1'),
  );
  (reopen.widget as InkWell).onTap!();
  reader = await wait((w) => w is ContinuousReader && w.bookId == 1);
  await wait(
    (w) =>
        w is IconButton &&
        w.key == const ValueKey('reader-page-next') &&
        w.onPressed != null,
  );
  await sample('paging-reopened');
  final reopened = capture();
  if ((reopened - beforeClose).abs() > 150 ||
      (await store.usageTotals()).attempts != 0 ||
      (await shelf.experience(1)).readingMode != 'paged') {
    throw StateError('Paging persistence or offline contract failed');
  }
  await File('${root.path}/paging-probe.json').writeAsString(
    jsonEncode({
      'verified': true,
      'synthetic': true,
      'units': book.units,
      'forwardPages': 160,
      'backPages': 96,
      'initial': initial,
      'coveredEnd': end,
      'beforeClose': beforeClose,
      'reopened': reopened,
      'peakSurfaces': peakSurfaces,
      'positions': positions,
      'realRequests': 0,
      'coverageVerified': true,
      'visibleRanges': covered.map((r) => [r.start, r.end]).toList(),
    }),
  );
}
