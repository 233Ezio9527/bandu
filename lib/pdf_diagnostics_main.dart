// Diagnostic-only entry. The packaging script requires lib/main.dart.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:pdfrx/pdfrx.dart';
import 'package:drift/drift.dart' show Variable;
import 'package:crypto/crypto.dart';

import 'core/read_scope.dart';
import 'core/pdf_text.dart';
import 'data/book_import.dart';
import 'core/source_fingerprint.dart';
import 'data/pdf_engine_input.dart';
import 'data/reader_store.dart';
import 'data/shelf_repository.dart';
import 'data/pdf_options.dart';
import 'main.dart' as app;
import 'ui/pdf_surface.dart';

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
    await File('${root.path}/pdf-probe-input.json').readAsString(),
  ) as Map;
  if (marker['synthetic'] != true ||
      marker['realRequests'] != 0 ||
      marker['cycles'] != 30 ||
      marker['workflowVersion'] != 2 ||
      await File('${root.path}/report.json').exists() ||
      await File('${root.path}/reader.sqlite').exists()) {
    throw StateError(
      'A fresh explicitly marked synthetic probe directory is required',
    );
  }
  final store = ReaderStore(File('${root.path}/reader.sqlite'));
  final library = Directory('${root.path}/originals');
  final probe = _Probe(root);
  var requests = 0;
  final errors = <String>[];
  final indexed = <int>{};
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
      await _cancelImport(probe, store, library, item, 'pdf');
      await probe.sample('import-resume-${(await store.books()).length + 1}', {
        'sourceBytes': item['bytes'] as int,
      });
      final result = await BookImportJob(
        store,
        library,
      ).run('${item['name']}.pdf', File(item['path'] as String).openRead());
      if (result.status != BookImportStatus.imported) {
        throw StateError(result.error);
      }
      final book = (await store.books()).singleWhere(
        (b) => b.id == result.bookId,
      );
      if (book.kind != 'pdf' || book.units != 0) {
        throw StateError('Unexpected imported PDF state');
      }
      await probe.sample('import-${book.id}', {
        'book': book.id,
        'pages': item['pages'] as int,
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
      final paged = marker['alternateModes'] == true && (cycle ~/ 2).isOdd;
      await ShelfRepository(store, root).savePdfReading(
        id,
        PdfReadingOptions(
          mode: paged ? 'paged' : 'scroll',
          fit: paged ? 'page' : 'width',
        ),
      );
      final tile = await probe.wait(
        (w) => w is InkWell && w.key == ValueKey('shelf-open-$id'),
      );
      (tile.widget as InkWell).onTap!();
      final element = await probe.wait((w) => w is PdfSurface);
      var surface = (element as StatefulElement).state as PdfSurfaceState;
      final readyDeadline = probe.watch.elapsed + const Duration(minutes: 2);
      while (!surface.controller.isReady) {
        if (probe.watch.elapsed > readyDeadline) {
          throw StateError('PDF viewer not ready');
        }
        await probe.frames(const Duration(milliseconds: 100));
      }
      if (!indexed.contains(id)) {
        final pauseDeadline = probe.watch.elapsed + const Duration(minutes: 2);
        while ((await store.pdfIndexState(id))?.indexed == null ||
            (await store.pdfIndexState(id))!.indexed < 8) {
          if (probe.watch.elapsed > pauseDeadline) {
            throw StateError('PDF index did not produce a partial prefix');
          }
          await probe.frames(const Duration(milliseconds: 50));
        }
        final requested = (await store.pdfIndexState(id))!;
        if (requested.complete) {
          throw StateError('Index cancellation arrived after completion');
        }
        await probe.sample('index-cancel-request-$id', {
          'book': id,
          'indexed': requested.indexed,
          'pages': requested.pages,
        });
        final back = await probe.wait(
          (w) => w is IconButton && w.tooltip == '返回书架',
        );
        (back.widget as IconButton).onPressed!();
        await probe.wait(
          (w) => w is InkWell && w.key == ValueKey('shelf-open-$id'),
        );
        await waitForPdfSurfaces();
        await store.waitForPdfIndex(id);
        final paused = (await store.pdfIndexState(id))!;
        if (paused.status != 'paused' ||
            paused.indexed < 8 ||
            paused.indexed >= paused.pages) {
          throw StateError(
            'Closing the reader did not pause a partial PDF index',
          );
        }
        final evidence = Directory('${root.path}/evidence');
        await evidence.create(recursive: true);
        final snapshot = '${evidence.path}/pdf-index-paused-$id.sqlite';
        await store.customStatement('VACUUM INTO ?', [snapshot]);
        final prefix = await _prefix(store, id, paused.indexed);
        await probe.sample('index-paused-$id', {
          'book': id,
          'indexed': paused.indexed,
          'pages': paused.pages,
          'units': paused.units,
          'blocks': paused.blocks,
          'snapshot': 'evidence/pdf-index-paused-$id.sqlite',
          'prefixSha256': prefix,
        });
        final reopen = await probe.wait(
          (w) => w is InkWell && w.key == ValueKey('shelf-open-$id'),
        );
        final deadline = probe.watch.elapsed + const Duration(minutes: 15);
        (reopen.widget as InkWell).onTap!();
        final reopened =
            await probe.wait((w) => w is PdfSurface) as StatefulElement;
        surface = reopened.state as PdfSurfaceState;
        TextButton? continueButton;
        while (continueButton == null) {
          if (probe.watch.elapsed > deadline) {
            throw StateError(
              'PDF indexing failed or timed out before Continue became ready',
            );
          }
          var initializedStatusVisible = false;
          TextButton? candidate;
          void inspect(Element element) {
            final widget = element.widget;
            if (widget is Text &&
                widget.data ==
                    '本地文字索引 ${paused.indexed}/${paused.pages} 页，不消耗 AI 用量') {
              initializedStatusVisible = true;
            }
            if (widget is TextButton &&
                widget.onPressed != null &&
                widget.child is Text &&
                (widget.child! as Text).data == '继续') {
              candidate = widget;
            }
            element.visitChildren(inspect);
          }

          inspect(reopened);
          if (surface.controller.isReady &&
              surface.currentPosition != null &&
              initializedStatusVisible) {
            continueButton = candidate;
          }
          if (continueButton == null) {
            await probe.frames(const Duration(milliseconds: 100));
          }
        }
        final resumeBefore = (await store.pdfIndexState(id))!;
        if (resumeBefore.status != 'paused' ||
            resumeBefore.indexed != paused.indexed ||
            await _prefix(store, id, paused.indexed) != prefix) {
          throw StateError(
            'PDF paused prefix changed before the production Continue action',
          );
        }
        final resumeRequestMs = probe.watch.elapsedMilliseconds;
        final resumeRequestUtcMs = DateTime.now()
            .toUtc()
            .millisecondsSinceEpoch;
        continueButton.onPressed!();
        var resumed = false;
        var nextSample = probe.watch.elapsed;
        while (true) {
          final state = await store.pdfIndexState(id);
          if (!resumed &&
              state != null &&
              state.indexed > paused.indexed &&
              ['running', 'complete'].contains(state.status)) {
            if (await _prefix(store, id, paused.indexed) != prefix) {
              throw StateError(
                'Continuing PDF indexing changed the committed prefix',
              );
            }
            final advance = <String, Object>{
              'book': id,
              'fromIndexed': paused.indexed,
              'before': _indexSnapshot(resumeBefore),
              'after': _indexSnapshot(state),
              'prefixSha256': prefix,
              'action': 'production-continue-button',
              'requestMs': resumeRequestMs,
              'requestUtcMs': resumeRequestUtcMs,
            };
            await probe.sample('index-resume-$id', advance);
            resumed = true;
          }
          if (state?.complete == true) {
            final expected = (marker['books'] as List)[id - 1] as Map;
            if (state!.pages != expected['pages']) {
              throw StateError('PDF page count differs');
            }
            final last = (await store.pdfPage(id, state.pages - 1))!;
            if (await store.permitsSource(
              id,
              SourceRange(last.start, last.end),
              visible: [],
              position: 0,
            )) {
              throw StateError('Indexing granted unread access');
            }
            indexed.add(id);
            if (await _prefix(store, id, paused.indexed) != prefix) {
              throw StateError(
                'Resuming PDF index changed an already committed page',
              );
            }
            await probe.sample('indexed-$id', {
              'book': id,
              'pages': state.pages,
              'units': state.units,
              'resumedFrom': paused.indexed,
              'prefixSha256': prefix,
            });
            if (marker['highlightStress'] == true) {
              await _seedSyntheticHighlights(store, id, state.pages);
              await surface.goToPage(0);
              await probe.sample('highlight-seeded-$id', {
                'book': id,
                'savedHighlights': 5000,
              });
            }
            break;
          }
          if (state?.status == 'failed' || probe.watch.elapsed > deadline) {
            throw StateError(
              'PDF indexing failed or timed out: ${state?.error}',
            );
          }
          if (probe.watch.elapsed >= nextSample) {
            await probe.sample('indexing-$id-${state?.indexed ?? 0}', {
              'book': id,
              'indexed': state?.indexed ?? 0,
            });
            nextSample = probe.watch.elapsed + const Duration(seconds: 10);
          }
          await probe.frames(const Duration(milliseconds: 100));
        }
      }
      if (cycle == 0) {
        final ctrl = surface.controller;
        final first = (await ctrl.loadPageText(1))!;
        await ctrl.textSelectionDelegate.setTextSelectionPointRange(
          PdfTextSelectionRange.fromPoints(
            PdfTextSelectionPoint(first, 0),
            PdfTextSelectionPoint(first, 6),
          ),
        );
        for (var page = 2; page <= 96; page++) {
          await PdfDocumentIndexInput(ctrl.document).load(page - 1);
          if (await ctrl.loadPageText(page) == null) {
            throw StateError('Page text missing');
          }
          if (page % 8 == 0) {
            await probe.frames(const Duration(milliseconds: 50));
          }
        }
        if (ctrl.cachedTextPageCount > 18 ||
            ctrl.cachedTextEstimatedBytes > 12 * 1024 * 1024) {
          throw StateError('Inactive text pages not evicted');
        }
        final selected = await surface.captureSelection(
          ctrl.textSelectionDelegate,
        );
        if (selected?.text != first.fullText.substring(0, 7)) {
          throw StateError('Live selection lost while cache evicted');
        }
        await probe.sample('text-cache-after-96-pages', {
          'cachedTextPages': ctrl.cachedTextPageCount,
          'cachedTextEstimatedBytes': ctrl.cachedTextEstimatedBytes,
          'protectedSelection': true,
        });
        await ctrl.textSelectionDelegate.clearTextSelection();
        await probe.frames(const Duration(milliseconds: 1600));
        final deadline = probe.watch.elapsed + const Duration(seconds: 20);
        while (!surface.controller.isReady ||
            surface.nativeDocumentRecycles == 0) {
          if (probe.watch.elapsed > deadline) {
            throw StateError('Native screen document did not recycle');
          }
          await probe.frames(const Duration(milliseconds: 100));
        }
        await probe.sample('native-screen-cache-recycled', {
          'recycles': surface.nativeDocumentRecycles,
          'measuredNativePages': surface.measuredNativePages,
        });
      }
      await probe.frames(const Duration(seconds: 1));
      await probe.rendered(surface);
      await probe.sample('reader-$cycle', {
        'cycle': cycle,
        'book': id,
        'readingMode': paged ? 'paged' : 'scroll',
        'displayPages': surface.controller.document.pages.length,
        'savedHighlightRectangles': surface.paintedHighlightRectCount,
        'cachedTextPages': surface.controller.cachedTextPageCount,
        'cachedTextEstimatedBytes': surface.controller.cachedTextEstimatedBytes,
      });
      var controller = surface.controller;
      final sourcePage =
          controller.layout.pageLayouts[(controller.pageNumber ?? 1) - 1];
      await controller.setZoom(
        controller.visibleRect.center,
        controller.viewSize.width / sourcePage.width * 1.1,
        duration: Duration.zero,
      );
      await probe.frames(const Duration(milliseconds: 100));
      final anchorBefore = surface.currentPosition!;
      final viewportBefore = controller.visibleRect;
      final zoomBefore = controller.currentZoom;
      await probe.sample('zoom-before-$cycle', {
        'cycle': cycle,
        'book': id,
        'readingMode': paged ? 'paged' : 'scroll',
      });
      await controller.setZoom(
        controller.visibleRect.center,
        controller.currentZoom * 1.7,
        duration: Duration.zero,
      );
      await probe.frames(const Duration(milliseconds: 200));
      await probe.rendered(surface);
      await probe.sample('zoom-after-$cycle', {
        'cycle': cycle,
        'book': id,
        'readingMode': paged ? 'paged' : 'scroll',
      });
      final viewport = controller.visibleRect;
      await controller.goToPosition(
        documentOffset:
            viewport.topLeft +
            Offset(viewport.width * .12, viewport.height * .12),
      );
      await probe.frames(const Duration(milliseconds: 200));
      await probe.rendered(surface);
      await probe.sample('pan-after-$cycle', {
        'cycle': cycle,
        'book': id,
        'readingMode': paged ? 'paged' : 'scroll',
      });
      await controller.goToPosition(
        documentOffset: viewportBefore.topLeft,
        zoom: zoomBefore,
      );
      await probe.frames(const Duration(milliseconds: 200));
      await probe.rendered(surface);
      controller = surface.controller;
      final reset = surface.currentPosition!;
      if (reset.page != anchorBefore.page ||
          (reset.fraction - anchorBefore.fraction).abs() > .02 ||
          (reset.xFraction - anchorBefore.xFraction).abs() > .02 ||
          (reset.zoomRatio! - anchorBefore.zoomRatio!).abs() > .005) {
        throw StateError('PDF source anchor changed after zoom/pan reset');
      }
      await probe.sample('zoom-reset-$cycle', {
        'cycle': cycle,
        'book': id,
        'readingMode': paged ? 'paged' : 'scroll',
        'sourceBefore': anchorBefore.toJson(),
      });
      if (cycle < 2) {
        await surface.goToPage(8);
        await probe.frames(const Duration(milliseconds: 100));
        for (var step = 0; step <= 24; step++) {
          if (step > 0) {
            final view = controller.visibleRect;
            await controller.goToPosition(
              documentOffset: view.topLeft + Offset(0, view.height * .5),
            );
          }
          await probe.frames(const Duration(milliseconds: 100));
          await probe.rendered(surface);
          await probe.sample('continuous-$id-$step', {
            'book': id,
            'cycle': cycle,
            'step': step,
            'readingMode': 'scroll',
          });
        }
      }
      final state = (await store.pdfIndexState(id))!;
      for (final fraction in [.5, .99]) {
        final page = (state.pages * fraction).floor();
        await surface.goToPage(page);
        await probe.frames(const Duration(milliseconds: 500));
        await probe.rendered(surface);
        await probe.sample('jump-$cycle-$fraction', {
          'cycle': cycle,
          'book': id,
          'page': page,
          'readingMode': paged ? 'paged' : 'scroll',
          'displayPages': surface.controller.document.pages.length,
          'cachedTextPages': surface.controller.cachedTextPageCount,
          'cachedTextEstimatedBytes':
              surface.controller.cachedTextEstimatedBytes,
        });
      }
      final back = await probe.wait(
        (w) => w is IconButton && w.tooltip == '返回书架',
      );
      (back.widget as IconButton).onPressed!();
      await probe.wait(
        (w) => w is InkWell && w.key == ValueKey('shelf-open-$id'),
      );
      await waitForPdfSurfaces();
      await probe.frames(const Duration(milliseconds: 750));
      if (probe.elements().any((e) => e.widget is PdfSurface)) {
        throw StateError('PDF surface remained mounted');
      }
      await probe.sample('closed-$cycle', {
        'cycle': cycle,
        'book': id,
        'savedAnchor': (await ShelfRepository(store, root).pdfAnchor(id))
            .toJson(),
      });
    }
    await probe.frames(const Duration(seconds: 10));
    await probe.sample('shelf-idle', {});
    runApp(const SizedBox.shrink());
    await probe.frames(const Duration(milliseconds: 300));
    await waitForPdfSurfaces();
    await store.close();
    final closedDatabaseSha256 =
        (await sha256.bind(File('${root.path}/reader.sqlite').openRead()).first)
            .toString();
    await probe.sample('library-closed', {
      'databaseSha256': closedDatabaseSha256,
      'databaseBytes': await File('${root.path}/reader.sqlite').length(),
    });
    if (requests != 0 || errors.isNotEmpty) {
      throw StateError('Unexpected request/framework error: $errors');
    }
    await File('${root.path}/report.json').writeAsString(
      const JsonEncoder.withIndent('  ').convert({
        'verified': true,
        'synthetic': true,
        'requests': requests,
        'cycles': 30,
        'cyclesPerBook': 15,
        'workflowVersion': 2,
        'extraIndexCancellationOpenClosePairs': 2,
        'alternateModes': marker['alternateModes'] == true,
        'highlightStress': marker['highlightStress'] == true,
        'mode': 'Complete BanduApp, Windows Release, hidden warm-up frames, callback navigation; actual PDFium JPEG/vector text decoding',
        'libraryClosedBeforeReport': true,
        'closedDatabaseSha256': closedDatabaseSha256,
        'screenshotsCaptured': false,
        'peakRssMiB': ProcessInfo.maxRss / 1048576,
        'phases': probe.phases,
        'limits': 'Not foreground FPS, real gesture latency, integrated GPU or Android PSS proof. No forced GC. Native document allocations measured separately from cache estimates.',
      }),
    );
  } catch (error, stack) {
    await File('${root.path}/error.txt').writeAsString('$error\n$stack');
  } finally {
    runApp(const SizedBox.shrink());
    await probe.frames(const Duration(milliseconds: 200));
    await waitForPdfSurfaces();
    await store.close();
  }
}

Future<String> _prefix(ReaderStore store, int id, int pages) async {
  final rows = await store
      .customSelect(
        'SELECT ordinal,start,end,hash,width,height,rotation FROM pdf_pages WHERE book_id=? AND ordinal<? ORDER BY ordinal',
        variables: [Variable(id), Variable(pages)],
      )
      .get();
  return sha256
      .convert(utf8.encode(jsonEncode(rows.map((r) => r.data).toList())))
      .toString();
}

Map<String, Object> _indexSnapshot(PdfIndexState state) => {
  'pages': state.pages,
  'indexed': state.indexed,
  'units': state.units,
  'blocks': state.blocks,
  'status': state.status,
};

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

Future<void> _seedSyntheticHighlights(
  ReaderStore store,
  int id,
  int pages,
) async {
  final samples = <({int start, int end, String text})>[];
  for (final fraction in [0.0, .5, .99]) {
    final page = (await store.pdfPage(id, (pages * fraction).floor()))!;
    final source = await store.selection(id, page.start, page.start + 64);
    samples.add((start: source.start, end: source.end, text: source.text));
  }
  await store.transaction(() async {
    for (var first = 0; first < 5000; first += 64) {
      await store.batch((batch) {
        for (var i = first; i < first + 64 && i < 5000; i++) {
          final source = samples[i % samples.length];
          batch.customStatement(
            'INSERT INTO quotes(book_id,start,end,body) VALUES(?,?,?,?)',
            [id, source.start, source.end, source.text],
          );
          batch.customStatement(
            '''INSERT INTO reading_marks
            (book_id,kind,start,end,body,label,note,created,updated,quote_id)
            VALUES(?,'highlight',?,?,'','','','','',last_insert_rowid())''',
            [id, source.start, source.end],
          );
        }
      });
    }
  });
  final count =
      (await store
              .customSelect(
                'SELECT count(*) n FROM quotes WHERE book_id=?',
                variables: [Variable(id)],
              )
              .getSingle())
          .read<int>('n');
  if (count != 5000) throw StateError('Synthetic highlight fixture incomplete');
}

class _Probe {
  _Probe(this.root);
  final Directory root;
  final watch = Stopwatch()..start();
  final phases = <Map<String, Object>>[];
  List<Element> elements() {
    final result = <Element>[];
    void visit(Element e) {
      result.add(e);
      e.visitChildren(visit);
    }

    final root = WidgetsBinding.instance.rootElement;
    if (root != null) visit(root);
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

  Future<void> rendered(PdfSurfaceState surface) async {
    final end = watch.elapsed + const Duration(seconds: 30);
    while (watch.elapsed < end) {
      final controller = surface.controller;
      if (controller.isReady &&
          surface.currentPosition != null &&
          controller.cachedPageImageBytes > 0 &&
          [
            for (
              var page = 0;
              page < controller.layout.pageLayouts.length;
              page++
            )
              if (controller.layout.pageLayouts[page].overlaps(
                    controller.visibleRect,
                  ) &&
                  controller.hasPagePreview(page + 1))
                page,
          ].isNotEmpty) {
        return;
      }
      await frames(const Duration(milliseconds: 100));
    }
    throw StateError('Visible PDF page did not produce a rendered preview');
  }

  Future<void> sample(String name, Map<String, Object> values) async {
    final surface = elements().where((e) => e.widget is PdfSurface).firstOrNull;
    final pdf = surface is StatefulElement
        ? surface.state as PdfSurfaceState
        : null;
    phases.add({
      'name': name,
      'utcMs': DateTime.now().toUtc().millisecondsSinceEpoch,
      'ms': watch.elapsedMilliseconds,
      'rssMiB': ProcessInfo.currentRss / 1048576,
      'peakRssMiB': ProcessInfo.maxRss / 1048576,
      'cachedImageBytes': PaintingBinding.instance.imageCache.currentSizeBytes,
      'cachedPageImageBytes': pdf?.controller.cachedPageImageBytes ?? 0,
      'nativeDocumentRecycles': pdf?.nativeDocumentRecycles ?? 0,
      'measuredNativePages': pdf?.measuredNativePages ?? 0,
      'mountedElements': elements().length,
      'pdfSurfaces': elements().where((e) => e.widget is PdfSurface).length,
      if (pdf?.controller.isReady == true)
        'view': {
          'pageNumber': pdf!.controller.pageNumber ?? 0,
          'zoom': pdf.controller.currentZoom,
          'left': pdf.controller.visibleRect.left,
          'top': pdf.controller.visibleRect.top,
          'width': pdf.controller.visibleRect.width,
          'height': pdf.controller.visibleRect.height,
          'matrix': pdf.controller.value.storage.toList(),
          'anchor': pdf.currentPosition?.toJson(),
          'renderedPages': [
            for (
              var page = 0;
              page < pdf.controller.layout.pageLayouts.length;
              page++
            )
              if (pdf.controller.layout.pageLayouts[page].overlaps(
                    pdf.controller.visibleRect,
                  ) &&
                  pdf.controller.hasPagePreview(page + 1))
                page,
          ],
        },
      ...values,
    });
    await File('${root.path}/stage.json')
        .writeAsString(jsonEncode(phases.last));
    await File('${root.path}/phases.jsonl')
        .writeAsString('${jsonEncode(phases.last)}\n', mode: FileMode.append);
  }
}
