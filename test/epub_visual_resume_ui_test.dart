import 'dart:io';

import 'package:bandu_reader/core/epub_visual_position.dart';
import 'package:bandu_reader/core/epub_presentation.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/book_import.dart';
import 'package:bandu_reader/data/chapter_rules.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/shelf_repository.dart';
import 'package:bandu_reader/data/reading_options.dart';
import 'package:bandu_reader/main.dart';
import 'package:bandu_reader/ui/continuous_reader.dart';
import 'package:bandu_reader/ui/epub_surface.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'epub_ingest_test.dart' show fixture;
import 'helpers/real_ui_wait.dart';
import 'helpers/reveal_control.dart';
import 'reading_workflow_test.dart' show closeTestStore, settleDatabase;

void main() {
  WidgetController.hitTestWarningShouldBeFatal = true;
  const image =
      '<svg xmlns:xlink="http://www.w3.org/1999/xlink"><image xlink:href="../Images/cover.png"/></svg>';
  testWidgets(
    'repeated identical images retain distinct visual anchors and keys through reflow',
    (tester) async {
      final root = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('bandu-visual-duplicates-'),
      ))!;
      final file = (await tester.runAsync(
        () async => fixture(
          root,
          documents: [image],
          assets: {
            'OEBPS/Images/cover.png': await File(
              'test/fixtures/epub-image-only/green.png',
            ).readAsBytes(),
          },
        ),
      ))!;
      final window = ReadingWindow(
        1,
        [const TextBlock(0, 0, '')],
        epubPath: file.path,
        presentation: [
          for (var i = 0; i < 3; i++)
            const EpubRun(
              0,
              0,
              EpubStyle(),
              image: 'OEBPS/Images/cover.png',
              document: 'OEBPS/Text/第0.xhtml',
            ),
        ],
      );
      final key = GlobalKey<EpubSurfaceState>();
      Widget page(int indent) => MaterialApp(
        home: Scaffold(
          body: EpubSurface(
            key: key,
            window: window,
            fontSize: 20,
            options: ReadingOptions(firstLineIndent: indent),
            onSelection: (_) {},
          ),
        ),
      );
      const second = EpubVisualPosition(
        offset: 0,
        document: 'OEBPS/Text/第0.xhtml',
        resource: 'OEBPS/Images/cover.png',
        occurrence: 1,
      );
      const third = EpubVisualPosition(
        offset: 0,
        document: 'OEBPS/Text/第0.xhtml',
        resource: 'OEBPS/Images/cover.png',
        occurrence: 2,
      );
      try {
        await tester.pumpWidget(page(0));
        await tester.pumpAndSettle();
        final a = key.currentState!.pointForAnchor(
          const SourceAnchor(0, 0, visual: second),
        );
        final b = key.currentState!.pointForAnchor(
          const SourceAnchor(0, 0, visual: third),
        );
        expect(a, isNotNull);
        expect(b, isNotNull);
        expect(b!.dy, greaterThan(a!.dy));
        await tester.pumpWidget(page(2));
        await tester.pumpAndSettle();
        expect(find.byType(EpubImage), findsNWidgets(3));
        expect(
          key.currentState!.pointForAnchor(
            const SourceAnchor(0, 0, visual: third),
          ),
          isNotNull,
        );
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        var done = false;
        waitForEpubImages().then((_) => done = true);
        await waitForRealUi(tester, () => done);
        await tester.runAsync(() => root.delete(recursive: true));
      }
    },
  );
  for (final size in [
    const Size(393, 852),
    const Size(852, 393),
    const Size(800, 1280),
    const Size(1280, 800),
  ]) {
    testWidgets(
      'merged image-only chapter restores second image and survives resize $size',
      (tester) async {
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        final root = (await tester.runAsync(
          () => Directory.systemTemp.createTemp('bandu-visual-resume-'),
        ))!;
        final store = ReaderStore.forTest(NativeDatabase.memory());
        final shelf = ShelfRepository(store, root);
        final id = (await tester.runAsync(() async {
          final path = await fixture(
            root,
            // A narrow Windows reader has a tall viewport and short images.
            // Extra trailing images separate this second-image anchor case
            // from the independently tested final-image/EOF clamp case.
            documents: List.filled(5, image),
            assets: {
              'OEBPS/Images/cover.png': await File(
                'test/fixtures/epub-image-only/green.png',
              ).readAsBytes(),
            },
          );
          final imported = await BookImportJob(
            store,
            Directory('${root.path}/originals'),
          ).run('合并纯图.epub', path.openRead());
          expect(imported.status, BookImportStatus.imported);
          final id = imported.bookId!, book = (await shelf.byId(id))!.book;
          for (var merged = 0; merged < 4; merged++) {
            await store.mergeChapterWithNext(
              book,
              (await store.chapters(id)).first,
            );
          }
          await store.saveReadingState(
            id,
            const ReadingState(offset: 0, chapterOrdinal: 0),
          );
          await shelf.saveEpubVisualPosition(
            id,
            const EpubVisualPosition(
              offset: 0,
              document: 'OEBPS/Text/第1.xhtml',
              resource: 'OEBPS/Images/cover.png',
              fraction: .2,
            ),
          );
          return id;
        }))!;
        var requests = 0;
        try {
          await tester.pumpWidget(
            BanduApp(
              store: store,
              library: Directory('${root.path}/originals'),
              container: root,
              requestFactory: () {
                requests++;
                throw StateError('No network');
              },
            ),
          );
          final open = find.byKey(ValueKey('shelf-open-$id'));
          await waitForRealUi(tester, () => open.evaluate().isNotEmpty);
          await revealControl(tester, open);
          await tester.tap(open);
          await settleDatabase(tester);
          await waitForRealUi(
            tester,
            () => find.byType(EpubImage).evaluate().length == 5,
          );
          final visual = (await tester.runAsync(
            () => shelf.epubVisualPosition(id),
          ))!;
          expect(visual.document, 'OEBPS/Text/第1.xhtml');
          double anchorDistance() {
            final surface = tester.state<EpubSurfaceState>(
              find.byType(EpubSurface),
            );
            final viewport = tester.getRect(find.byType(ContinuousReader));
            final point = surface.pointForAnchor(
              SourceAnchor(0, 0, visual: visual),
            );
            expect(point, isNotNull);
            return (point!.dy - viewport.top - 28).abs();
          }

          void describeGeometry(String stage) {
            final scrollers = tester.stateList<ScrollableState>(
              find.descendant(
                of: find.byType(ContinuousReader),
                matching: find.byType(Scrollable),
              ),
            );
            debugPrint(
              'EPUB $stage exact anchor distance=${anchorDistance()} viewport=${tester.getRect(find.byType(ContinuousReader))} images=${[for (final e in find.byType(EpubImage).evaluate()) tester.getRect(find.byElementPredicate((element) => identical(element, e)))]} scroll=${[for (final s in scrollers) '${s.position.pixels}/${s.position.maxScrollExtent}/${s.position.viewportDimension}']} visual=${visual.toJson()} targetVisual=${tester.widget<ContinuousReader>(find.byType(ContinuousReader)).targetVisual?.toJson()}',
            );
          }

          try {
            await waitForRealUi(tester, () => anchorDistance() < 4);
          } catch (_) {
            describeGeometry('initial');
            rethrow;
          }
          expect(visual.offset, 0);
          expect(visual.resource, 'OEBPS/Images/cover.png');
          expect(visual.occurrence, 0);
          expect(visual.fraction, closeTo(.2, .000000001));
          describeGeometry('before-resize');
          final beforeWidth = tester
              .getRect(find.byType(ContinuousReader))
              .width;
          tester.view.physicalSize = Size(size.width + 24, size.height);
          try {
            await waitForRealUi(
              tester,
              () =>
                  tester.getRect(find.byType(ContinuousReader)).width >
                      beforeWidth + 1 &&
                  anchorDistance() < 8,
              reason: 'the resized reader must restore the same image point at its reading inset',
            );
          } catch (_) {
            describeGeometry('resized');
            rethrow;
          }
          expect(anchorDistance(), lessThan(8));
          final back = find.byWidgetPredicate(
            (w) => w is IconButton && w.tooltip == '返回书架',
          );
          await tester.tap(back);
          await waitForRealUi(
            tester,
            () =>
                find.byType(ContinuousReader).evaluate().isEmpty &&
                open.evaluate().isNotEmpty,
          );
          final saved = (await tester.runAsync(
            () => shelf.epubVisualPosition(id),
          ))!;
          expect(saved.document, visual.document);
          expect(saved.sameImage(visual), true);
          expect(saved.fraction, closeTo(visual.fraction, .000000001));
          await revealControl(tester, open);
          await tester.tap(open);
          await settleDatabase(tester);
          await waitForRealUi(
            tester,
            () => find.byType(EpubImage).evaluate().length == 5,
          );
          await waitForRealUi(tester, () => anchorDistance() < 8);
          expect(
            (await tester.runAsync(() => store.readStatistics(id)))!.units,
            0,
          );
          expect(
            (await tester.runAsync(() => store.usageTotals()))!.attempts,
            0,
          );
          expect(requests, 0);
          expect(tester.takeException(), isNull);
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          await closeTestStore(tester, store);
          var done = false;
          waitForEpubImages().then((_) => done = true);
          await waitForRealUi(tester, () => done);
          await tester.runAsync(() => root.delete(recursive: true));
        }
      },
      variant: TargetPlatformVariant({
        TargetPlatform.windows,
        TargetPlatform.android,
      }),
    );
  }
}
