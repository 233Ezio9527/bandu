import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:bandu_reader/core/epub_source.dart';
import 'package:bandu_reader/core/epub_visual_position.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/book_import.dart';
import 'package:bandu_reader/data/chapter_rules.dart';
import 'package:bandu_reader/data/reader_experience.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/shelf_repository.dart';
import 'package:bandu_reader/main.dart';
import 'package:bandu_reader/ui/epub_surface.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import 'analysis_reader_test.dart' show until, screenshot;
import '../test/epub_ingest_test.dart' show fixture;

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  WidgetController.hitTestWarningShouldBeFatal = true;
  testWidgets(
    'native zero-text EPUB turns by image position without granting text scope',
    (tester) async {
      const output = String.fromEnvironment('BANDU_TEST_OUTPUT');
      if (output.isEmpty) throw StateError('Owned output required');
      final root = await Directory(output).createTemp('paging-images-v054-'),
          capture = GlobalKey();
      final store = ReaderStore(File('${root.path}/reader.sqlite')),
          shelf = ShelfRepository(store, root);
      final assets = <String, List<int>>{};
      for (var i = 0; i < 3; i++) {
        assets['OEBPS/Images/page$i.png'] = await File(
          'test/fixtures/visual-anchors/page$i.png',
        ).readAsBytes();
      }
      var requests = 0;
      bool enabled(String name) =>
          find.byKey(ValueKey(name)).evaluate().isNotEmpty &&
          tester.widget<IconButton>(find.byKey(ValueKey(name))).onPressed !=
              null;
      EpubVisualPosition current() {
        final rect = tester.getRect(
          find.byKey(const ValueKey('chapter-scroll')),
        );
        return tester
            .state<EpubSurfaceState>(find.byType(EpubSurface))
            .anchorAt(rect.top + 1)!
            .visual!;
      }

      final visited = <EpubVisualPosition>[];
      try {
        final source = await fixture(
          root,
          assets: assets,
          documents: [
            for (var i = 0; i < 3; i++)
              '<svg xmlns:xlink="http://www.w3.org/1999/xlink"><image xlink:href="../Images/page$i.png"/></svg>',
          ],
        );
        final result = await BookImportJob(
          store,
          Directory('${root.path}/originals'),
        ).run('分页图片.epub', source.openRead());
        expect(result.status, BookImportStatus.imported, reason: result.error);
        final id = result.bookId!,
            book = (await shelf.byId(result.bookId!))!.book;
        for (var i = 0; i < 2; i++) {
          await store.mergeChapterWithNext(
            book,
            (await store.chapters(id)).first,
          );
        }
        await shelf.saveExperience(
          id,
          const ReaderExperience(readingMode: 'paged'),
        );
        await tester.pumpWidget(
          RepaintBoundary(
            key: capture,
            child: BanduApp(
              store: store,
              library: Directory('${root.path}/originals'),
              container: root,
              requestFactory: () {
                requests++;
                throw StateError('Offline image fixture');
              },
            ),
          ),
        );
        await until(
          tester,
          () async =>
              find.byKey(ValueKey('shelf-open-$id')).evaluate().isNotEmpty,
        );
        await tester.tap(find.byKey(ValueKey('shelf-open-$id')));
        await until(tester, () async => enabled('reader-page-next'));
        visited.add(current());
        for (var i = 0; i < 25 && enabled('reader-page-next'); i++) {
          final before = current();
          await tester.tap(find.byKey(const ValueKey('reader-page-next')));
          await until(tester, () async {
            final after = current();
            return enabled('reader-page-prev') &&
                (!after.sameImage(before) ||
                    after.fraction > before.fraction + .001);
          });
          await tester.pump(const Duration(milliseconds: 100));
          visited.add(current());
        }
        expect(enabled('reader-page-next'), false);
        expect(visited.map((v) => v.resource).toSet().length, 3);
        final last = current();
        await tester.tap(find.byKey(const ValueKey('reader-page-prev')));
        await until(
          tester,
          () async =>
              !current().sameImage(last) ||
              current().fraction < last.fraction - .001,
        );
        await screenshot(capture, '${root.path}/01-image-paging.png');
        expect(book.units, 0);
        expect((await store.readStatistics(id)).units, 0);
        expect((await store.usageTotals()).attempts, 0);
        expect(requests, 0);
        expect(tester.takeException(), isNull);
        await File('${root.path}/evidence.json').writeAsString(
          jsonEncode({
            'verified': true,
            'synthetic': true,
            'units': 0,
            'readUnits': 0,
            'realRequests': requests,
            'visited': visited.map((v) => v.toJson()).toList(),
          }),
        );
      } catch (e, st) {
        await File('${root.path}/error.txt').writeAsString('$e\n$st');
        try {
          await screenshot(capture, '${root.path}/error.png');
        } catch (_) {}
        rethrow;
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await waitForEpubImages();
        await store.close();
      }
    },
  );
  testWidgets(
    'native paged reader turns, selects paragraphs, reflows and resumes',
    (tester) async {
      const output = String.fromEnvironment('BANDU_TEST_OUTPUT');
      if (output.isEmpty) throw StateError('Owned output required');
      final root = await Directory(output).createTemp('paging-v054-');
      final file = File('${root.path}/novel.txt');
      final text = List.generate(
        800,
        (i) => '段落$i，银狐来到河岸寻找旧日的地图，与朋友回忆旅途的见闻。👩🏽‍🚀\n\n',
      ).join();
      await file.writeAsString(text);
      final store = ReaderStore(File('${root.path}/reader.sqlite')),
          shelf = ShelfRepository(store, root),
          capture = GlobalKey();
      var requests = 0;
      bool enabled(String name) =>
          find.byKey(ValueKey(name)).evaluate().isNotEmpty &&
          tester.widget<IconButton>(find.byKey(ValueKey(name))).onPressed !=
              null;
      final positions = <int>[];
      int sourceStart() {
        final viewport = tester.getRect(
          find.byKey(const ValueKey('chapter-scroll')),
        );
        final anchors = tester
            .stateList<EpubSurfaceState>(find.byType(EpubSurface))
            .map((s) => s.anchorAt(viewport.top + 1))
            .whereType<SourceAnchor>()
            .toList();
        return anchors.first.offset;
      }

      void expectFullTopLine() {
        final viewport = tester.getRect(
          find.byKey(const ValueKey('chapter-scroll')),
        );
        final anchor = tester
            .stateList<EpubSurfaceState>(find.byType(EpubSurface))
            .map((s) => s.anchorAt(viewport.top + 1))
            .whereType<SourceAnchor>()
            .first;
        expect(
          anchor.globalY,
          greaterThanOrEqualTo(viewport.top - .5),
          reason: 'Reopening a fixed text page must not clip its first line',
        );
      }

      try {
        final id = await store.addBook('原生固定分页', file.path),
            assembler = BlockAssembler();
        await store.addBlocks(id, [
          ...assembler.add(text),
          ...assembler.finish(),
        ]);
        await store.addChapters(id, [ChapterEntry('超长章节', '', 0, text.length)]);
        await store.setState(id, 'ready');
        await shelf.saveExperience(
          id,
          const ReaderExperience(readingMode: 'paged', pageAnimation: 'slide'),
        );
        await tester.pumpWidget(
          RepaintBoundary(
            key: capture,
            child: BanduApp(
              store: store,
              library: root,
              container: root,
              requestFactory: () {
                requests++;
                throw StateError('Offline fixture');
              },
            ),
          ),
        );
        await until(
          tester,
          () async => find.text('原生固定分页').evaluate().isNotEmpty,
        );
        await tester.tap(find.byKey(ValueKey('shelf-open-$id')));
        await until(tester, () async => enabled('reader-page-next'));
        await screenshot(capture, '${root.path}/01-first-page.png');
        for (var i = 0; i < 12; i++) {
          final before = sourceStart();
          await tester.tap(find.byKey(const ValueKey('reader-page-next')));
          await until(
            tester,
            () async => enabled('reader-page-next') && sourceStart() > before,
          );
          positions.add(sourceStart());
        }
        final beforeBack = sourceStart();
        await tester.tap(find.byKey(const ValueKey('reader-page-prev')));
        await until(
          tester,
          () async => enabled('reader-page-next') && sourceStart() < beforeBack,
        );
        await screenshot(capture, '${root.path}/02-turned-page.png');
        // Reopen the start to make the expected cross-paragraph quote explicit.
        await tester.tap(find.byTooltip('返回书架'));
        await until(
          tester,
          () async =>
              find.byKey(ValueKey('shelf-open-$id')).evaluate().isNotEmpty,
        );
        await store.saveReadingState(
          id,
          const ReadingState(offset: 0, chapterOrdinal: 0, fontSize: 20),
        );
        await tester.tap(find.byKey(ValueKey('shelf-open-$id')));
        await until(tester, () async => enabled('reader-page-next'));
        final surface = tester
            .stateList<EpubSurfaceState>(find.byType(EpubSurface))
            .first;
        const from = 3;
        final to = text.indexOf('段落2') + 8;
        final a = surface.pointForSource(from)! + const Offset(0, 8),
            b = surface.pointForSource(to)! + const Offset(0, 8);
        final drag = await tester.startGesture(
          a,
          kind: ui.PointerDeviceKind.mouse,
        );
        await tester.pump(const Duration(milliseconds: 80));
        await drag.moveTo(b);
        await tester.pump(const Duration(milliseconds: 80));
        await drag.up();
        await until(
          tester,
          () async => find.text('原文 [$from, $to)').evaluate().isNotEmpty,
        );
        await tester.sendKeyEvent(
          LogicalKeyboardKey.pageDown,
          physicalKey: PhysicalKeyboardKey.pageDown,
        );
        await tester.pump(const Duration(milliseconds: 250));
        expect(find.text('原文 [$from, $to)'), findsOneWidget);
        await tester.tap(find.text('保存划线'));
        await until(tester, () async => (await store.quotes(id)).isNotEmpty);
        final quote = (await store.quotes(id)).single;
        expect(quote.text, text.substring(from, to));
        await tester.tap(find.byTooltip('增大字号'));
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.text('原文 [$from, $to)'), findsOneWidget);
        await screenshot(capture, '${root.path}/03-selection-reflow.png');
        await tester.tap(find.byKey(const ValueKey('reader-page-next')));
        await until(
          tester,
          () async => enabled('reader-page-next') && sourceStart() > 0,
        );
        final beforeClose = sourceStart();
        await tester.tap(find.byTooltip('返回书架'));
        await until(
          tester,
          () async =>
              find.byKey(ValueKey('shelf-open-$id')).evaluate().isNotEmpty,
        );
        await tester.tap(find.byKey(ValueKey('shelf-open-$id')));
        await until(tester, () async => enabled('reader-page-next'));
        expect((sourceStart() - beforeClose).abs(), lessThan(100));
        await screenshot(capture, '${root.path}/04-reopened.png');
        expectFullTopLine();
        expect(requests, 0);
        expect((await store.usageTotals()).attempts, 0);
        expect(tester.takeException(), isNull);
        await File('${root.path}/evidence.json').writeAsString(
          jsonEncode({
            'verified': true,
            'synthetic': true,
            'schema': store.schemaVersion,
            'realRequests': requests,
            'pages': positions,
            'selection': [from, to],
            'quote': quote.text,
            'quoteSha256': sha256.convert(utf8.encode(quote.text)).toString(),
            'sourceSha256': (await sha256.bind(file.openRead()).first)
                .toString(),
            'beforeClose': beforeClose,
            'reopened': sourceStart(),
            'mode': 'Windows Profile software rendering',
          }),
        );
      } catch (e, st) {
        await File('${root.path}/error.txt').writeAsString('$e\n$st');
        try {
          await screenshot(capture, '${root.path}/error.png');
        } catch (_) {}
        rethrow;
      } finally {
        tester.testTextInput.unregister();
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 200));
        await store.close();
      }
    },
  );
}
