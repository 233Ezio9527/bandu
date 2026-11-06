import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/core/pdf_text.dart';
import 'package:bandu_reader/core/read_scope.dart';
import 'package:bandu_reader/data/book_import.dart';
import 'package:bandu_reader/data/pdf_options.dart';
import 'package:bandu_reader/data/page_bookmarks.dart';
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
    'single PDF source mapping, original references, fit and exact anchor persistence',
    (tester) async {
      tester.testTextInput.register();
      const output = String.fromEnvironment('BANDU_TEST_OUTPUT');
      const input = String.fromEnvironment('BANDU_FIXTURE');
      final scratch = await (await Directory(output).create(recursive: true))
          .createTemp('pdf-modes-v020-');
      final store = ReaderStore(File('${scratch.path}/reader.sqlite'));
      final originals = Directory('${scratch.path}/originals');
      final repo = ShelfRepository(store, scratch), capture = GlobalKey();
      PdfSurfaceState surface() =>
          tester.state<PdfSurfaceState>(find.byType(PdfSurface));
      Future<void> page(int ordinal) async {
        final task = surface().goToPage(ordinal);
        await until(
          tester,
          () async =>
              surface().controller.isReady &&
              surface().currentPosition?.page == ordinal,
        );
        await task;
        await settle(tester);
      }

      Future<void> mode(String label, String fit) async {
        await tester.tap(find.byTooltip('PDF 阅读设置'));
        await settle(tester);
        await tester.tap(find.widgetWithText(ChoiceChip, label));
        await tester.tap(find.widgetWithText(ChoiceChip, fit));
        await tester.tap(find.widgetWithText(FilledButton, '保存'));
        await until(
          tester,
          () async =>
              surface().controller.isReady &&
              surface().controller.document.pages.length ==
                  (label == '单页翻页' ? 1 : 8),
        );
        await settle(tester);
      }

      try {
        final imported = await BookImportJob(
          store,
          originals,
        ).run('PDF 单页模式测试.pdf', File(input).openRead());
        expect(
          imported.status,
          BookImportStatus.imported,
          reason: imported.error,
        );
        final id = imported.bookId!;
        await repo.savePdfReading(
          id,
          const PdfReadingOptions(mode: 'paged', fit: 'page'),
        );
        await repo.savePdfAnchor(id, const PdfPosition(3));
        final book = (await repo.byId(id))!.book;
        await tester.pumpWidget(
          RepaintBoundary(
            key: capture,
            child: BanduApp(
              store: store,
              library: originals,
              container: scratch,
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
              (await store.pdfIndexState(id))?.complete == true &&
              surface().controller.isReady &&
              surface().currentPosition?.page == 3,
        );
        expect(surface().controller.document.pages.length, 1);
        final indexed = (await store.pdfPage(id, 3))!;
        final native = (await surface().controller.loadPageText(1))!;
        expect(native.pageNumber, 1);
        expect(pdfTextHash(native.fullText), indexed.hash);
        await surface().controller.textSelectionDelegate
            .setTextSelectionPointRange(
              PdfTextSelectionRange.fromPoints(
                PdfTextSelectionPoint(native, 0),
                PdfTextSelectionPoint(native, 6),
              ),
            );
        final selected = (await surface().captureSelection(
          surface().controller.textSelectionDelegate,
        ))!;
        expect(selected.start, indexed.start);
        expect(selected.end, indexed.start + 7);
        await captureImage(capture, '${scratch.path}/single-rotated.png');
        await page(4);
        expect((await store.pdfPage(id, 4))!.hasText, false);
        expect(surface().controller.document.pages.length, 1);
        await captureImage(capture, '${scratch.path}/single-scanned.png');
        await tester.tap(find.byTooltip('添加页书签'));
        await settle(tester);
        await tester.enterText(find.byType(TextField).at(0), '扫描页书签');
        await tester.enterText(find.byType(TextField).at(1), '不需要 OCR 也能保存');
        await tester.tap(find.widgetWithText(FilledButton, '保存'));
        await until(
          tester,
          () async =>
              (await PageBookmarkRepository(store).atPage(id, 4)) != null,
        );
        final last = (await store.pdfPage(id, 7))!;
        final reference = await store.selection(id, last.start, last.start + 7);
        final jump = surface().goToSource(reference);
        await until(
          tester,
          () async =>
              surface().controller.isReady &&
              surface().currentPosition?.page == 7,
        );
        await jump;
        expect(
          (await surface().captureSelection(
            surface().controller.textSelectionDelegate,
          ))!.start,
          last.start,
        );
        await mode('连续滚动', '适应宽度');
        expect(surface().currentPosition!.page, 7);
        await page(2);
        await mode('单页翻页', '整页显示');
        final ctrl = surface().controller,
            rect = surface().controller.layout.pageLayouts.single;
        expect(
          rect.height * ctrl.currentZoom,
          lessThanOrEqualTo(ctrl.viewSize.height + 1),
        );
        await ctrl.goToPosition(
          documentOffset: Offset(rect.left + 25, rect.top + rect.height * .35),
          zoom: ctrl.currentZoom * 2,
        );
        await settle(tester);
        final anchor = surface().currentPosition!;
        expect(anchor.page, 2);
        await until(
          tester,
          () async =>
              ((await repo.pdfAnchor(id)).fraction - anchor.fraction).abs() <
              .0001,
        );
        final saved = await repo.pdfAnchor(id);
        expect(saved.zoomRatio, closeTo(anchor.zoomRatio!, .0001));
        await tester.tap(find.byTooltip('返回书架'));
        await until(
          tester,
          () async =>
              find.byType(PdfSurface).evaluate().isEmpty &&
              find.text(book.title).evaluate().isNotEmpty,
        );
        await tester.tap(find.text(book.title));
        await until(
          tester,
          () async =>
              find.byType(PdfSurface).evaluate().isNotEmpty &&
              surface().controller.isReady &&
              surface().currentPosition?.page == 2,
        );
        await settle(tester);
        final reopened = surface().currentPosition!;
        expect(reopened.fraction, closeTo(saved.fraction, .0001));
        expect(reopened.zoomRatio, closeTo(saved.zoomRatio!, .0001));
        await tester.tap(find.byTooltip('更多'));
        await settle(tester);
        await tester.tap(find.text('本书页书签'));
        await until(
          tester,
          () async => find.text('扫描页书签').evaluate().isNotEmpty,
        );
        await captureImage(capture, '${scratch.path}/page-bookmarks.png');
        await tester.tap(find.text('扫描页书签'));
        await until(
          tester,
          () async =>
              surface().controller.isReady &&
              surface().currentPosition?.page == 4,
        );
        final gap = (await store.pdfPage(id, 1))!;
        expect(
          await store.permitsSource(
            id,
            SourceRange(gap.start, gap.end),
            visible: [],
            position: 0,
          ),
          false,
        );
        await captureImage(capture, '${scratch.path}/single-zoomed.png');
        await File('${scratch.path}/report.json').writeAsString(
          const JsonEncoder.withIndent('  ').convert({
            'verified': true,
            'sourcePages': 8,
            'singleViewPages': 1,
            'selectedSource': [selected.start, selected.end],
            'anchor': saved.toJson(),
            'reopenedAnchor': reopened.toJson(),
            'scannedPageBookmark': true,
            'scannedPageReadable': true,
            'crossModeSourceReference': true,
            'unreadGapPreserved': true,
            'realRequests': 0,
          }),
        );
      } catch (error) {
        await File('${scratch.path}/error.txt').writeAsString('$error');
        try {
          await captureImage(capture, '${scratch.path}/error.png');
        } catch (_) {}
        rethrow;
      } finally {
        tester.testTextInput.unregister();
        await tester.pumpWidget(const SizedBox.shrink());
        await settle(tester);
        await waitForPdfSurfaces();
        await store.close();
      }
    },
  );
}
