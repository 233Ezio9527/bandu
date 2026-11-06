import 'dart:io';

import 'package:bandu_reader/ai/key_vault.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/book_import.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/main.dart';
import 'package:bandu_reader/ui/epub_surface.dart';
import 'package:bandu_reader/ui/continuous_reader.dart';
import 'package:bandu_reader/ui/reading_history_page.dart';
import 'package:bandu_reader/ui/reader_workspace.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'epub_ingest_test.dart' show fixture;
import 'helpers/reveal_control.dart';
import 'helpers/real_ui_wait.dart';
import 'reading_workflow_test.dart' show closeTestStore, settleDatabase;

class _Vault implements KeyVault {
  int reads = 0;
  @override
  Future<String?> read(String id) async {
    reads++;
    throw StateError('No paid work in image-only reading');
  }

  @override
  Future<void> write(String id, String value) async =>
      throw StateError('Not used');
  @override
  Future<void> delete(String id) async => throw StateError('Not used');
}

Future<void> _imagesDone(WidgetTester tester) async {
  var done = false;
  waitForEpubImages().then((_) => done = true);
  for (var i = 0; i < 200 && !done; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 20)),
    );
    await tester.pump(const Duration(milliseconds: 10));
  }
  expect(done, true);
}

void main() {
  WidgetController.hitTestWarningShouldBeFatal = true;
  const image =
      '<svg xmlns:xlink="http://www.w3.org/1999/xlink"><image xlink:href="../Images/cover.png"/></svg>';
  Future<int> import(ReaderStore store, Directory root) async {
    final source = await fixture(
      root,
      documents: [image, image],
      assets: {
        'OEBPS/Images/cover.png': await File(
          'test/fixtures/epub-image-only/green.png',
        ).readAsBytes(),
      },
    );
    final result = await BookImportJob(
      store,
      Directory('${root.path}/originals'),
    ).run('纯图阅读.epub', source.openRead());
    expect(result.status, BookImportStatus.imported, reason: result.error);
    await store.saveReadingState(
      result.bookId!,
      const ReadingState(offset: 0, fontSize: 24, chapterOrdinal: 1),
    );
    return result.bookId!;
  }

  String current(WidgetTester tester) => tester
      .widget<EpubSurface>(find.byType(EpubSurface))
      .window
      .presentation
      .where((r) => r.image != null)
      .single
      .document!;
  Future<void> expectDocument(
    WidgetTester tester,
    int ordinal,
  ) => waitForRealUi(
    tester,
    () {
      if (find.byType(ContinuousReader).evaluate().isEmpty ||
          find.byType(EpubSurface).evaluate().length != 1) {
        return false;
      }
      final images = tester
          .widget<EpubSurface>(find.byType(EpubSurface))
          .window
          .presentation
          .where((piece) => piece.image != null)
          .toList();
      return images.length == 1 &&
          images.single.document == 'OEBPS/Text/第$ordinal.xhtml' &&
          tester
              .widgetList<RawImage>(
                find.descendant(
                  of: find.byType(EpubSurface),
                  matching: find.byType(RawImage),
                ),
              )
              .any((image) => image.image != null) &&
          tester
                  .widget<ContinuousReader>(find.byType(ContinuousReader))
                  .chapter
                  .ordinal ==
              ordinal;
    },
    reason:
        'the real reader and rendered image must both change to chapter $ordinal',
  );
  Finder icon(String tooltip) =>
      find.byWidgetPredicate((w) => w is IconButton && w.tooltip == tooltip);
  Finder history(int ordinal) => find.byWidgetPredicate(
    (w) =>
        w is ListTile &&
        w.subtitle is Text &&
        ((w.subtitle as Text).data ?? '').contains('图片章节 ${ordinal + 1}'),
  );

  for (final size in [
    const Size(393, 852),
    const Size(852, 393),
    const Size(800, 1280),
    const Size(1280, 800),
  ]) {
    testWidgets(
      'zero-text EPUB chapter restore and history fit $size',
      (tester) async {
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        final root = (await tester.runAsync(
          () => Directory.systemTemp.createTemp('bandu-images-ui-'),
        ))!;
        final store = ReaderStore.forTest(NativeDatabase.memory()),
            vault = _Vault();
        var requests = 0;
        final id = (await tester.runAsync(() => import(store, root)))!;
        try {
          await tester.pumpWidget(
            BanduApp(
              store: store,
              library: Directory('${root.path}/originals'),
              container: root,
              vault: vault,
              requestFactory: () {
                requests++;
                throw StateError('No network');
              },
            ),
          );
          await waitForRealUi(
            tester,
            () => find.byKey(ValueKey('shelf-open-$id')).evaluate().isNotEmpty,
          );
          await revealControl(tester, find.byKey(ValueKey('shelf-open-$id')));
          await tester.tap(find.byKey(ValueKey('shelf-open-$id')));
          await expectDocument(tester, 1);
          expect(current(tester), 'OEBPS/Text/第1.xhtml');
          expect(find.text('这本书没有可阅读的正文'), findsNothing);
          // Exercise the default toolbar position. The old fixed100px drag
          // workaround would now move a safe toolbar onto the chapter footer.
          final explain = find.byKey(const ValueKey('explain-visible'));
          if (explain.evaluate().isNotEmpty) {
            expect(tester.widget<OutlinedButton>(explain).onPressed, isNull);
          }
          await tester.tap(icon('上一章'));
          await expectDocument(tester, 0);
          expect(current(tester), 'OEBPS/Text/第0.xhtml');
          // This scenario visits the chapter before returning to it in history.
          // Wait for the production500ms save debounce, then inspect that row.
          await settleDatabase(tester);
          expect(
            (await tester.runAsync(() => store.readingVisits(bookId: id)))!
                .any((visit) => visit.chapterOrdinal == 0),
            true,
          );
          try {
            await waitForRealUi(
              tester,
              () =>
                  tester.widget<IconButton>(icon('下一章')).onPressed != null &&
                  icon('下一章').hitTestable().evaluate().isNotEmpty,
            );
          } catch (_) {
            final workspace = tester.widget<ReaderWorkspace>(
              find.byType(ReaderWorkspace),
            );
            final toolbar = find.byKey(workspace.toolbarKey!);
            debugPrint(
              'EPUB chapter controls: next=${tester.getRect(icon('下一章'))}, toolbar=${tester.getRect(toolbar)}, enabled=${tester.widget<IconButton>(icon('下一章')).onPressed != null}, source=${current(tester)}, chapter=${tester.widget<ContinuousReader>(find.byType(ContinuousReader)).chapter.ordinal}',
            );
            rethrow;
          }
          await tester.tap(icon('下一章'));
          await expectDocument(tester, 1);
          await tester.tap(icon('返回书架'));
          await waitForRealUi(
            tester,
            () =>
                find.byType(ContinuousReader).evaluate().isEmpty &&
                find.byKey(ValueKey('shelf-open-$id')).evaluate().isNotEmpty,
          );
          final state = (await tester.runAsync(() => store.readingState(id)))!;
          expect(state.offset, 0);
          expect(state.chapterOrdinal, 1);
          expect(state.fontSize, 24);
          await revealControl(tester, find.byKey(ValueKey('shelf-open-$id')));
          await tester.tap(find.byKey(ValueKey('shelf-open-$id')));
          await expectDocument(tester, 1);
          expect(current(tester), 'OEBPS/Text/第1.xhtml');
          await tester.tap(find.byTooltip('更多'));
          await tester.pumpAndSettle();
          await tester.tap(find.text('阅读历史'));
          await waitForRealUi(
            tester,
            () =>
                find.byType(ReadingHistoryPage).evaluate().isNotEmpty &&
                find.byType(CircularProgressIndicator).evaluate().isEmpty,
          );
          await tester.pumpAndSettle();
          // The earlier chapter can lie outside the lazy list's mounted
          // window on a short landscape screen. Reveal it by real scrolling
          // before requiring its interactive row to exist.
          await tester.scrollUntilVisible(
            history(0),
            100,
            scrollable: find
                .descendant(
                  of: find.byType(ReadingHistoryPage),
                  matching: find.byType(Scrollable),
                )
                .first,
          );
          await revealControl(tester, history(0));
          await tester.tap(history(0).first);
          await expectDocument(tester, 0);
          await settleDatabase(tester);
          expect(current(tester), 'OEBPS/Text/第0.xhtml');
          expect(
            (await tester.runAsync(() => store.readStatistics(id)))!.units,
            0,
          );
          expect(
            (await tester.runAsync(() => store.usageTotals()))!.attempts,
            0,
          );
          expect(vault.reads, 0);
          expect(requests, 0);
          expect(tester.takeException(), isNull);
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          await closeTestStore(tester, store);
          await _imagesDone(tester);
          // Retain owned synthetic sources for failure inspection. Flutter's
          // ordinary image cache may still have a pending decoder handle.
        }
      },
      variant: TargetPlatformVariant({
        TargetPlatform.windows,
        TargetPlatform.android,
      }),
    );
  }

  testWidgets(
    'cross-book history opens the recorded zero-text chapter rather than the last saved chapter',
    (tester) async {
      final root = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('bandu-images-history-ui-'),
      ))!;
      final store = ReaderStore.forTest(NativeDatabase.memory());
      late int imageBook, other;
      await tester.runAsync(() async {
        imageBook = await import(store, root);
        await store.recordReadingVisit(
          imageBook,
          'explicit-earlier-image',
          0,
          chapterOrdinal: 0,
        );
        other = await store.addBook('另一本', '/owned.txt');
        await store.addBlocks(other, [const TextBlock(0, 0, '这本书有正文。')]);
        await store.setState(other, 'ready');
      });
      try {
        await tester.pumpWidget(
          BanduApp(
            store: store,
            library: Directory('${root.path}/originals'),
            container: root,
            vault: _Vault(),
          ),
        );
        await waitForRealUi(
          tester,
          () => find.byKey(ValueKey('shelf-open-$other')).evaluate().isNotEmpty,
        );
        await revealControl(tester, find.byKey(ValueKey('shelf-open-$other')));
        await tester.tap(find.byKey(ValueKey('shelf-open-$other')));
        await settleDatabase(tester);
        await tester.tap(find.byTooltip('更多'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('阅读历史'));
        await waitForRealUi(
          tester,
          () =>
              find.byType(ReadingHistoryPage).evaluate().isNotEmpty &&
              find.byType(CircularProgressIndicator).evaluate().isEmpty,
        );
        await tester.pumpAndSettle();
        await tester.tap(find.byType(SwitchListTile));
        await waitForRealUi(
          tester,
          () => find.byType(CircularProgressIndicator).evaluate().isEmpty,
        );
        await tester.pumpAndSettle();
        await revealControl(tester, history(0));
        await tester.tap(history(0).first);
        await expectDocument(tester, 0);
        await settleDatabase(tester);
        expect(current(tester), 'OEBPS/Text/第0.xhtml');
        expect(
          (await tester.runAsync(() => store.readingState(imageBook)))!
              .chapterOrdinal,
          0,
        );
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await closeTestStore(tester, store);
        await _imagesDone(tester);
        // Retain this owned synthetic fixture for failure/source inspection.
      }
    },
  );
}
