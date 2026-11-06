import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/core/read_scope.dart';
import 'package:bandu_reader/data/book_import.dart';
import 'package:bandu_reader/data/pdf_engine_input.dart';
import 'package:bandu_reader/data/pdf_index_job.dart';
import 'package:bandu_reader/data/pdf_options.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/shelf_repository.dart';
import 'package:bandu_reader/main.dart';
import 'package:bandu_reader/ui/pdf_surface.dart';
import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart' show kProfileMode;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart' hide captureImage;
import 'package:integration_test/integration_test.dart';
import 'package:pdfrx/pdfrx.dart';

import 'navigation_tools_reader_test.dart' show captureImage, settle, until;

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets(
    'saved PDF highlights beyond newest thirty, source keyboard pages and responsive fit/custom zoom',
    (tester) async {
      const output = String.fromEnvironment('BANDU_TEST_OUTPUT');
      const input = String.fromEnvironment('BANDU_FIXTURE');
      final scratch = await (await Directory(output).create(recursive: true))
          .createTemp('pdf-adaptive-v021-');
      final store = ReaderStore(File('${scratch.path}/reader.sqlite'));
      final originals = Directory('${scratch.path}/originals');
      final repo = ShelfRepository(store, scratch), capture = GlobalKey();
      PdfSurfaceState surface() =>
          tester.state<PdfSurfaceState>(find.byType(PdfSurface));
      final observed = <Map<String, Object?>>[];
      Future<void> key(LogicalKeyboardKey value, int page) async {
        surface().controller.requestFocus();
        await settle(tester);
        expect(
          surface().controller.focusNode?.hasFocus,
          true,
          reason: 'PDF keyboard events require the reader focus after a frame',
        );
        final physical = value == LogicalKeyboardKey.pageDown
            ? PhysicalKeyboardKey.pageDown
            : value == LogicalKeyboardKey.home
            ? PhysicalKeyboardKey.home
            : PhysicalKeyboardKey.end;
        final handled = await tester.sendKeyEvent(
          value,
          platform: 'windows',
          physicalKey: physical,
        );
        await File('${scratch.path}/keyboard-state.json').writeAsString(
          jsonEncode({
            'logical': value.keyId,
            'physical': physical.usbHidUsage,
            'handled': handled,
            'focused': surface().controller.focusNode?.hasFocus,
            'control': HardwareKeyboard.instance.isControlPressed,
            'meta': HardwareKeyboard.instance.isMetaPressed,
            'position': surface().currentPosition?.toJson(),
          }),
        );
        await until(
          tester,
          () async =>
              surface().controller.isReady &&
              surface().currentPosition?.page == page,
        );
        await settle(tester);
        expect(
          surface().controller.focusNode?.hasFocus,
          true,
          reason: 'A source-page transition must retain keyboard focus',
        );
      }

      Future<void> resize(Size size, String fit) async {
        await tester.binding.setSurfaceSize(size);
        await settle(tester);
        await File('${scratch.path}/resize-state.json').writeAsString(
          jsonEncode({
            'requested': [size.width, size.height],
            'fit': fit,
            'followsFit': surface().followsFit,
            'position': surface().currentPosition?.toJson(),
            'viewport': [
              surface().controller.viewSize.width,
              surface().controller.viewSize.height,
            ],
          }),
        );
        await until(
          tester,
          () async => surface().controller.isReady && surface().followsFit,
        );
        final ctrl = surface().controller,
            rect = surface().controller.layout.pageLayouts.single;
        expect(
          rect.width * ctrl.currentZoom,
          fit == 'width'
              ? closeTo(ctrl.viewSize.width - 16, 1)
              : lessThanOrEqualTo(ctrl.viewSize.width + 1),
        );
        if (fit == 'page') {
          expect(
            rect.height * ctrl.currentZoom,
            lessThanOrEqualTo(ctrl.viewSize.height + 1),
          );
        }
        expect(surface().currentPosition!.zoomRatio, isNull);
        observed.add({
          'width': size.width,
          'height': size.height,
          'fit': fit,
          'viewportWidth': ctrl.viewSize.width,
          'viewportHeight': ctrl.viewSize.height,
          'pageWidth': rect.width * ctrl.currentZoom,
          'pageHeight': rect.height * ctrl.currentZoom,
        });
      }

      try {
        await pdfrxFlutterInitialize();
        final imported = await BookImportJob(
          store,
          originals,
        ).run('PDF 自适应与划线.pdf', File(input).openRead());
        expect(imported.status, BookImportStatus.imported);
        final id = imported.bookId!,
            book = (await repo.byId(imported.bookId!))!.book;
        final indexInput = PdfBatchedIndexInput(book.path, 8);
        try {
          await PdfIndexJob(store).run(id, book.path, indexInput);
        } finally {
          await indexInput.close();
        }
        final first = (await store.pdfPage(id, 0))!,
            last = (await store.pdfPage(id, 7))!;
        await store.saveQuote(
          await store.selection(id, first.start, first.start + 7),
        );
        final markId = (await store.readingMarks(id)).single.id;
        for (var i = 0; i < 50; i++) {
          await store.saveQuote(
            await store.selection(id, last.start, last.start + 7),
          );
        }
        expect(
          (await store.quotes(id)).every((q) => q.start == last.start),
          true,
        );
        await repo.savePdfReading(
          id,
          const PdfReadingOptions(mode: 'paged', fit: 'page'),
        );
        await tester.pumpWidget(
          RepaintBoundary(
            key: capture,
            child: BanduApp(
              store: store,
              library: originals,
              container: scratch,
              platform: TargetPlatform.android,
              requestFactory: () => throw StateError('Network disabled'),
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
              find.byType(PdfSurface).evaluate().isNotEmpty &&
              surface().controller.isReady &&
              surface().paintedHighlightRectCount > 0,
        );
        await settle(tester);
        expect(surface().followsFit, true);
        await captureImage(capture, '${scratch.path}/older-highlight.png');
        await key(LogicalKeyboardKey.pageDown, 1);
        await tester.sendKeyDownEvent(
          LogicalKeyboardKey.shiftLeft,
          platform: 'windows',
          physicalKey: PhysicalKeyboardKey.shiftLeft,
        );
        await tester.sendKeyEvent(
          LogicalKeyboardKey.pageDown,
          platform: 'windows',
          physicalKey: PhysicalKeyboardKey.pageDown,
        );
        await tester.sendKeyUpEvent(
          LogicalKeyboardKey.shiftLeft,
          platform: 'windows',
          physicalKey: PhysicalKeyboardKey.shiftLeft,
        );
        await settle(tester);
        expect(surface().currentPosition!.page, 1);
        await key(LogicalKeyboardKey.home, 0);
        await key(LogicalKeyboardKey.end, 7);
        for (final size in [
          const Size(393, 852),
          const Size(852, 393),
          const Size(800, 1280),
          const Size(1280, 800),
        ]) {
          await resize(size, 'page');
        }
        await captureImage(capture, '${scratch.path}/landscape-fit-page.png');
        await tester.tap(find.byTooltip('PDF 阅读设置'));
        await settle(tester);
        await tester.tap(find.widgetWithText(ChoiceChip, '适应宽度'));
        await tester.tap(find.widgetWithText(FilledButton, '保存'));
        await until(
          tester,
          () async => surface().controller.isReady && surface().followsFit,
        );
        for (final size in [const Size(393, 852), const Size(852, 393)]) {
          await resize(size, 'width');
        }
        final ctrl = surface().controller,
            rect = surface().controller.layout.pageLayouts.single;
        await ctrl.goToPosition(
          documentOffset: Offset(
            rect.left + rect.width * .08,
            rect.top + rect.height * .3,
          ),
          zoom: ctrl.currentZoom * 2,
        );
        await settle(tester);
        expect(surface().followsFit, false);
        final custom = surface().currentPosition!;
        await tester.binding.setSurfaceSize(const Size(393, 852));
        await settle(tester);
        final resized = surface().currentPosition!;
        expect(resized.page, 7);
        expect(resized.zoomRatio, closeTo(custom.zoomRatio!, .001));
        expect(resized.fraction, closeTo(custom.fraction, .001));
        await store.deleteReadingMark(id, markId);
        await tester.tap(find.byTooltip('返回书架'));
        await until(
          tester,
          () async =>
              find.byType(PdfSurface).evaluate().isEmpty &&
              find.text(book.title).evaluate().isNotEmpty,
        );
        await repo.savePdfAnchor(id, const PdfPosition(0));
        await tester.tap(find.text(book.title));
        await until(
          tester,
          () async =>
              surface().controller.isReady &&
              surface().currentPosition?.page == 0,
        );
        await settle(tester);
        expect(surface().paintedHighlightRectCount, 0);
        final gap = (await store.pdfPage(id, 3))!;
        expect(
          await store.permitsSource(
            id,
            SourceRange(gap.start, gap.end),
            visible: [],
            position: 0,
          ),
          false,
        );
        await captureImage(
          capture,
          '${scratch.path}/portrait-without-deleted-highlight.png',
        );
        await File('${scratch.path}/report.json').writeAsString(
          const JsonEncoder.withIndent('  ').convert({
            'verified': true,
            'sourcePages': 8,
            'initialHighlights': 51,
            'olderHighlightRendered': true,
            'deletedHighlightRemoved': true,
            'keyboardSourcePagesVerified': true,
            'modifierDidNotTurnPage': true,
            'layouts': observed,
            'customBefore': custom.toJson(),
            'customAfter': resized.toJson(),
            'unreadGapPreserved': true,
            'realRequests': 0,
            'platform':
                'Android policy in Windows ${kProfileMode ? "Profile" : "Debug"}; device touch/PSS untested',
          }),
        );
      } catch (error) {
        await File('${scratch.path}/error.txt').writeAsString('$error');
        try {
          await captureImage(capture, '${scratch.path}/error.png');
        } catch (_) {}
        rethrow;
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await settle(tester);
        await waitForPdfSurfaces();
        await store.close();
        await tester.binding.setSurfaceSize(null);
      }
    },
  );
}
