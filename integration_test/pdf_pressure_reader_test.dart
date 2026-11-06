import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/core/read_scope.dart';
import 'package:bandu_reader/data/book_import.dart';
import 'package:bandu_reader/data/pdf_engine_input.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/shelf_repository.dart';
import 'package:bandu_reader/main.dart';
import 'package:bandu_reader/ui/pdf_surface.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart' hide captureImage;
import 'package:integration_test/integration_test.dart';
import 'package:pdfrx/pdfrx.dart';

import 'navigation_tools_reader_test.dart' show captureImage, settle, until;

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets(
    'large PDF index rotation, text eviction, protected selection, viewport restoration and unread gaps',
    (tester) async {
      const output = String.fromEnvironment('BANDU_TEST_OUTPUT');
      final input = File(
        'D:/codex-toolchains/benchmarks/pdf-v019-full/pressure-1000.pdf',
      );
      final scratch = await (await Directory(output).create(recursive: true))
          .createTemp('pdf-pressure-v019-');
      final store = ReaderStore(File('${scratch.path}/reader.sqlite'));
      final originals = Directory('${scratch.path}/originals');
      final repo = ShelfRepository(store, scratch), capture = GlobalKey();
      var requests = 0;
      Future<void> stage(String text) async {
        debugPrint('PDF pressure stage: $text');
        await File('${scratch.path}/stage.txt').writeAsString(text);
      }

      try {
        final imported = await BookImportJob(
          store,
          originals,
        ).run('1000 页 PDF 原生压力.pdf', input.openRead());
        expect(
          imported.status,
          BookImportStatus.imported,
          reason: imported.error,
        );
        final id = imported.bookId!,
            book = (await repo.byId(imported.bookId!))!.book;
        await tester.pumpWidget(
          RepaintBoundary(
            key: capture,
            child: BanduApp(
              store: store,
              platform: TargetPlatform.android,
              library: originals,
              container: scratch,
              requestFactory: () {
                requests++;
                throw StateError('Network disabled');
              },
            ),
          ),
        );
        await until(
          tester,
          () async => find.text(book.title).evaluate().isNotEmpty,
        );
        await tester.tap(find.text(book.title));
        await until(
          tester,
          () async =>
              (await store.pdfIndexState(id))?.indexed != null &&
              (await store.pdfIndexState(id))!.indexed >= 8,
        );
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
        // No forced frames while paused: Android may stop frame production, so
        // cancellation must arrive directly from the lifecycle observer.
        await Future<void>.delayed(const Duration(milliseconds: 500));
        final paused = (await store.pdfIndexState(id))!;
        expect(paused.status, 'paused');
        await Future<void>.delayed(const Duration(milliseconds: 250));
        expect((await store.pdfIndexState(id))!.indexed, paused.indexed);
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        await settle(tester);
        expect((await store.pdfIndexState(id))!.status, 'paused');
        await tester.tap(find.widgetWithText(TextButton, '继续'));
        await until(
          tester,
          () async => (await store.pdfIndexState(id))?.complete == true,
        );
        await stage('full local index completed in bounded native batches');
        final surface = tester.state<PdfSurfaceState>(find.byType(PdfSurface));
        await surface.goToPage(500);
        await settle(tester);
        final ctrl = surface.controller, native = ctrl.document;
        final text = (await ctrl.loadPageText(501))!;
        expect(text.fullText, contains('SOURCE PAGE 501 OF 1000'));
        await ctrl.textSelectionDelegate.setTextSelectionPointRange(
          PdfTextSelectionRange.fromPoints(
            PdfTextSelectionPoint(text, 0),
            PdfTextSelectionPoint(text, 6),
          ),
        );
        for (var n = 0; n < 96; n++) {
          await PdfDocumentIndexInput(native).load(n);
          expect(await ctrl.loadPageText(n + 1), isNotNull);
          if (n % 8 == 0) await settle(tester);
        }
        await tester.pump(const Duration(seconds: 2));
        expect(
          surface.nativeDocumentRecycles,
          0,
          reason: 'An active selection protects its native document',
        );
        expect(ctrl.cachedTextPageCount, lessThanOrEqualTo(18));
        final cachedPagesBeforeRelease = ctrl.cachedTextPageCount;
        final source = (await surface.captureSelection(
          ctrl.textSelectionDelegate,
        ))!;
        expect(source.text, text.fullText.substring(0, 7));
        final pageBefore = ctrl.pageNumber;
        final rectBefore = ctrl.layout.pageLayouts[500];
        final fractionBefore =
            (ctrl.visibleRect.top - rectBefore.top) / rectBefore.height;
        final zoomBefore =
            ctrl.currentZoom * rectBefore.width / ctrl.viewSize.width;
        await stage('clearing selection permits idle native cache release');
        await ctrl.textSelectionDelegate.clearTextSelection();
        await until(
          tester,
          () async =>
              surface.nativeDocumentRecycles > 0 && surface.controller.isReady,
        );
        await settle(tester);
        final fresh = surface.controller,
            rectAfter = surface.controller.layout.pageLayouts[500];
        expect(identical(fresh, ctrl), false);
        expect(fresh.pageNumber, pageBefore);
        final fractionAfter =
            (fresh.visibleRect.top - rectAfter.top) / rectAfter.height;
        final zoomAfter =
            fresh.currentZoom * rectAfter.width / fresh.viewSize.width;
        expect(fractionAfter, closeTo(fractionBefore, .01));
        expect(zoomAfter, closeTo(zoomBefore, .01));
        expect(surface.measuredNativePages, lessThan(64));
        expect((await fresh.loadPageText(501))!.fullText, text.fullText);
        await captureImage(capture, '${scratch.path}/after-release.png');
        final gap = (await store.pdfPage(id, 200))!;
        expect(
          await store.permitsSource(
            id,
            SourceRange(gap.start, gap.end),
            visible: [],
            position: source.start,
          ),
          false,
        );
        expect(requests, 0);
        await tester.pumpWidget(const SizedBox.shrink());
        await waitForPdfSurfaces();
        await File('${scratch.path}/report.json').writeAsString(
          const JsonEncoder.withIndent('  ').convert({
            'verified': true,
            'synthetic': true,
            'pages': 1000,
            'bytes': await input.length(),
            'protectedSelection': source.text,
            'cachePagesBeforeRelease': cachedPagesBeforeRelease,
            'pausedWithoutFrames': true,
            'manuallyResumedFromPage': paused.indexed,
            'recycles': surface.nativeDocumentRecycles,
            'pageBefore': pageBefore,
            'fractionBefore': fractionBefore,
            'fractionAfter': fractionAfter,
            'zoomBefore': zoomBefore,
            'zoomAfter': zoomAfter,
            'unreadGapPreserved': true,
            'requests': requests,
            'peakRssMiB': ProcessInfo.maxRss / 1048576,
            'limits': 'Android UI/lifecycle policy emulated in Windows Profile software rendering; not Release process-private memory or Android PSS proof.',
          }),
        );
        await stage('verified');
      } catch (error) {
        await File('${scratch.path}/error.txt').writeAsString('$error');
        try {
          await captureImage(capture, '${scratch.path}/error.png');
        } catch (_) {}
        rethrow;
      } finally {
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        await tester.pumpWidget(const SizedBox.shrink());
        await waitForPdfSurfaces();
        await store.close();
      }
    },
  );
}
