import 'dart:convert';
import 'dart:io';
import 'dart:ui' show PointerDeviceKind;

import 'package:bandu_reader/ai/chat_client.dart';
import 'package:bandu_reader/ai/key_vault.dart';
import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';

import 'package:bandu_reader/core/read_scope.dart';
import 'package:bandu_reader/data/book_import.dart';
import 'package:bandu_reader/data/library_backup.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/shelf_repository.dart';
import 'package:bandu_reader/main.dart';
import 'package:bandu_reader/ui/pdf_surface.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart' hide captureImage;
import 'package:integration_test/integration_test.dart';
import 'package:pdfrx/pdfrx.dart';

import 'navigation_tools_reader_test.dart' show captureImage, settle, until;

class _Vault implements KeyVault {
  @override
  Future<String?> read(String id) async => 'local-fake';
  @override
  Future<void> write(String id, String value) async {}
  @override
  Future<void> delete(String id) async {}
}

class _Request extends ChatRequest {
  _Request(this.capture);
  final void Function(List<Map<String, String>>) capture;
  @override
  Stream<ChatEvent> stream(
    ApiProfile profile,
    String key,
    List<Map<String, String>> messages, {
    Uri? testEndpoint,
  }) async* {
    capture(messages);
    yield const ChatEvent(text: '## PDF 伴读\n\n这是**已选文字**的离线测试解释。');
    yield const ChatEvent(usage: 25, finish: 'stop');
  }
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  WidgetController.hitTestWarningShouldBeFatal = true;
  testWidgets(
    'native PDF text geometry, real selection, scanned pages, strict reads and backup',
    (tester) async {
      const output = String.fromEnvironment('BANDU_TEST_OUTPUT');
      const input = String.fromEnvironment('BANDU_FIXTURE');
      final scratch = await (await Directory(output).create(recursive: true))
          .createTemp('pdf-v019-');
      final store = ReaderStore(File('${scratch.path}/reader.sqlite'));
      final originals = Directory('${scratch.path}/originals');
      final repo = ShelfRepository(store, scratch), capture = GlobalKey();
      final sent = <List<Map<String, String>>>[];
      Future<void> stage(String value) async {
        debugPrint('PDF stage: $value');
        await File('${scratch.path}/stage.txt').writeAsString(value);
      }

      PdfSurfaceState surface() =>
          tester.state<PdfSurfaceState>(find.byType(PdfSurface));
      tester.testTextInput.register();
      try {
        final imported = await BookImportJob(
          store,
          originals,
        ).run('合成 PDF 文字与扫描测试.pdf', File(input).openRead());
        expect(
          imported.status,
          BookImportStatus.imported,
          reason: imported.error,
        );
        final id = imported.bookId!,
            book = (await repo.byId(imported.bookId!))!.book;
        final ai = AiRepository(store);
        await ai.saveProfile(
          const ApiProfile(
            id: 'mock',
            name: '离线测试',
            baseUrl: 'https://example.com',
            model: 'mock',
            isDefault: true,
          ),
        );
        await ai.saveSettings(
          id,
          const CompanionSettings(profileId: 'mock', recall: false),
        );
        await tester.pumpWidget(
          RepaintBoundary(
            key: capture,
            child: BanduApp(
              store: store,
              library: originals,
              container: scratch,
              vault: _Vault(),
              requestFactory: () => _Request(sent.add),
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
          () async => (await store.pdfIndexState(id))?.complete == true,
        );
        await until(
          tester,
          () async => (await store.readStatistics(id)).units > 0,
        );
        final state = (await store.pdfIndexState(id))!;
        expect(state.pages, 8);
        expect((await store.pdfPage(id, 4))!.hasText, false);
        final first = (await store.pdfPage(id, 0))!,
            second = (await store.pdfPage(id, 1))!;
        expect(
          await store.permitsSource(
            id,
            SourceRange(second.start, second.end),
            visible: [],
            position: first.end,
          ),
          false,
        );
        final initialReads = (await store.readStatistics(id)).units;
        expect(initialReads, lessThanOrEqualTo(first.unitEnd));
        await captureImage(capture, '${scratch.path}/reader.png');
        await stage('real mouse text selection');
        final viewer = surface(), ctrl = viewer.controller;
        final text = (await ctrl.loadPageText(1))!;
        final range = PdfPageTextRange(pageText: text, start: 0, end: 7);
        final pageRect = ctrl.layout.pageLayouts.first;
        final doc = ctrl.document;
        final rect = range.bounds.toRectInDocument(
          page: doc.pages.first,
          pageRect: pageRect,
        );
        final context = tester.element(find.byType(PdfViewer));
        final local = ctrl.textSelectionDelegate.doc2local.rectToLocal(
          context,
          rect,
        )!;
        final render = context.findRenderObject() as RenderBox;
        final gesture = await tester.createGesture(
          kind: PointerDeviceKind.mouse,
        );
        await gesture.addPointer(
          location: render.localToGlobal(local.centerLeft),
        );
        await gesture.down(
          render.localToGlobal(Offset(local.left + 1, local.center.dy)),
        );
        await gesture.moveTo(
          render.localToGlobal(Offset(local.right - 1, local.center.dy)),
          timeStamp: const Duration(milliseconds: 500),
        );
        await gesture.up();
        await until(
          tester,
          () async => ctrl.textSelectionDelegate.hasSelectedText,
        );
        final selected = await viewer.captureSelection(
          ctrl.textSelectionDelegate,
        );
        expect(selected, isNotNull);
        expect(selected!.text, contains('PDF'));
        expect(
          (await store.selection(id, selected.start, selected.end)).text,
          selected.text,
        );
        await gesture.removePointer();
        await until(
          tester,
          () async => find
              .text('原文 [${selected.start}, ${selected.end})')
              .evaluate()
              .isNotEmpty,
        );
        await captureImage(capture, '${scratch.path}/selection.png');
        await tester.tap(find.widgetWithText(FilledButton, '解释选文'));
        await until(
          tester,
          () async => (await ai.history(id)).firstOrNull?.status == 'complete',
        );
        expect(sent.length, 1);
        expect(jsonDecode(sent.single.last['content']!)['选文'], selected.text);
        await until(
          tester,
          () async => find.text('追问 / 继续讨论').evaluate().isNotEmpty,
        );
        await tester.ensureVisible(find.text('追问 / 继续讨论'));
        await tester.tap(find.text('追问 / 继续讨论'));
        await until(
          tester,
          () async => find
              .byKey(const ValueKey('follow-up-input'))
              .evaluate()
              .isNotEmpty,
        );
        await tester.enterText(
          find.byKey(const ValueKey('follow-up-input')),
          '再解释一下这几个字。',
        );
        await tester.tap(find.widgetWithText(FilledButton, '发送追问'));
        await until(
          tester,
          () async =>
              sent.length == 2 &&
              (await ai.history(id)).first.status == 'complete',
        );
        await until(
          tester,
          () async => find.text('追问：再解释一下这几个字。').evaluate().isNotEmpty,
        );
        expect(find.text('正在核对这条记录的允许范围…'), findsNothing);
        await settle(tester);
        await captureImage(capture, '${scratch.path}/follow-up.png');
        await tester.pageBack();
        await settle(tester);
        await stage('cross-page canonical selection and supplementary Unicode');
        final nextText = (await ctrl.loadPageText(2))!;
        await ctrl.textSelectionDelegate.setTextSelectionPointRange(
          PdfTextSelectionRange.fromPoints(
            PdfTextSelectionPoint(text, text.fullText.length - 9),
            PdfTextSelectionPoint(nextText, 7),
          ),
        );
        final across = (await viewer.captureSelection(
          ctrl.textSelectionDelegate,
        ))!;
        expect(across.start, first.end - 9);
        expect(across.end, second.start + 8);
        expect(across.text, contains('\n'));
        expect(
          await store.permitsSource(
            id,
            SourceRange(across.start, across.end),
            visible: [],
            position: first.end,
          ),
          false,
        );
        await ctrl.textSelectionDelegate.clearTextSelection();
        await viewer.goToPage(7);
        await settle(tester);
        final emojiText = (await ctrl.loadPageText(8))!;
        expect(emojiText.fullText, contains('A💡B😀C𝄞D'));
        final a = emojiText.fullText.indexOf('💡');
        await ctrl.textSelectionDelegate.setTextSelectionPointRange(
          PdfTextSelectionRange.fromPoints(
            PdfTextSelectionPoint(emojiText, a + 1),
            PdfTextSelectionPoint(emojiText, a + 1),
          ),
        );
        final emoji = (await viewer.captureSelection(
          ctrl.textSelectionDelegate,
        ))!;
        expect(emoji.text, '💡');
        await ctrl.textSelectionDelegate.clearTextSelection();
        await stage(
          'scanned page, portrait layout and persisted page coordinate',
        );
        await tester.binding.setSurfaceSize(const Size(390, 780));
        await viewer.goToPage(4);
        await settle(tester);
        await captureImage(capture, '${scratch.path}/scan-portrait.png');
        expect(
          (await store.pdfPage(id, 4))!.end,
          (await store.pdfPage(id, 4))!.start,
        );
        await tester.tap(find.byTooltip('返回书架'));
        await settle(tester);
        await waitForPdfSurfaces();
        expect(await repo.pdfPosition(id), 4);
        await tester.tap(find.text(book.title));
        await until(
          tester,
          () async =>
              find.byType(PdfSurface).evaluate().isNotEmpty &&
              surface().controller.isReady,
        );
        await settle(tester);
        expect(surface().controller.pageNumber, 5);
        await captureImage(capture, '${scratch.path}/restored.png');
        await tester.pumpWidget(const SizedBox.shrink());
        await waitForPdfSurfaces();
        await tester.binding.setSurfaceSize(null);
        final backup = LibraryBackup(store, scratch, scratch);
        final archive = await backup.create(
          Directory('${scratch.path}/backup'),
        );
        final preview = await backup.inspect(archive);
        expect(preview.metadata['schema'], 16);
        expect(sent.length, 2);
        await File('${scratch.path}/report.json').writeAsString(
          const JsonEncoder.withIndent('  ').convert({
            'verified': true,
            'synthetic': true,
            'bookId': id,
            'schema': store.schemaVersion,
            'pages': state.pages,
            'units': state.units,
            'blocks': state.blocks,
            'initialReadUnits': initialReads,
            'selection': [selected.start, selected.end, selected.text],
            'crossPage': [across.start, across.end, across.text],
            'supplementary': emoji.text,
            'scanHasText': false,
            'savedSourcePage': 4,
            'realRequests': 0,
            'mockRequests': sent.length,
            'backup': archive.path,
            'restore': preview.directory,
            'peakRssMiB': ProcessInfo.maxRss / 1048576,
            'limits': 'Windows Profile software rendering, portrait constraint layout; not Android hardware/PSS proof.',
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
        tester.testTextInput.unregister();
        await tester.pumpWidget(const SizedBox.shrink());
        await waitForPdfSurfaces();
        await tester.binding.setSurfaceSize(null);
        await store.close();
      }
    },
  );
}
