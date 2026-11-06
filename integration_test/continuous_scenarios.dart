import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:bandu_reader/core/epub_source.dart';
import 'package:bandu_reader/core/ingest_worker.dart';
import 'package:bandu_reader/data/migration_snapshot.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/main.dart';
import 'package:bandu_reader/ui/epub_surface.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

void runContinuousScenarios({required bool epub}) {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  if (epub) {
    testWidgets(
      'EPUB old library: cover, logical chapter controls, source preservation',
      (tester) async {
        const fixture = String.fromEnvironment('BANDU_FIXTURE');
        const output = String.fromEnvironment('BANDU_TEST_OUTPUT');
        final scratch = await (await Directory(output).create(recursive: true))
            .createTemp('epub-v04-');
        final database = File('${scratch.path}/reader.sqlite');
        final oldCopy = File(
          '${File(fixture).parent.path}/reader-before.sqlite',
        );
        if (await oldCopy.exists()) {
          await oldCopy.copy(database.path);
          await snapshotBeforeUpgrade(database.path);
        }
        final store = ReaderStore(database);
        final capture = GlobalKey();
        try {
          int id;
          if (await oldCopy.exists()) {
            final book = (await store.books()).singleWhere(
              (b) => b.path.endsWith('.epub'),
            );
            id = book.id;
            await store.customStatement(
              'UPDATE books SET title=?,path=? WHERE id=?',
              ['EPUB 章节验证', fixture, id],
            );
          } else {
            id = await store.addBook('EPUB 章节验证', fixture);
            await IngestJob().run(
              fixture,
              (b) => store.addBlocks(id, b),
              (_) {},
              onChapters: (c) => store.addChapters(id, c),
            );
            await store.setState(id, 'ready');
          }
          final original = (await store.window(id, 0, count: 2)).text;
          await store.saveReadingState(id, const ReadingState());
          await tester.pumpWidget(
            RepaintBoundary(
              key: capture,
              child: BanduApp(store: store, library: scratch),
            ),
          );
          await tester.pumpAndSettle();
          await tester.tap(find.text('EPUB 章节验证'));
          await _settle(tester);
          expect((await store.window(id, 0, count: 2)).text, original);
          expect(find.byTooltip('下一阅读窗口'), findsNothing);
          for (var i = 0; i < 50; i++) {
            await tester.pump(const Duration(milliseconds: 100));
            if (tester
                .renderObjectList<RenderImage>(find.byType(RawImage))
                .any((r) => r.image != null)) {
              break;
            }
          }
          expect(
            tester
                .renderObjectList<RenderImage>(find.byType(RawImage))
                .any((r) => r.image != null),
            true,
          );
          await _capture(tester, capture, '${scratch.path}/cover.png');
          final chapters = await store.chapters(id);
          expect(
            chapters.where((c) => c.title == '第一章').length,
            greaterThanOrEqualTo(1),
          );
          final firstChapter = chapters.firstWhere((c) => c.title == '第一章');
          for (var i = 0; i < firstChapter.ordinal; i++) {
            await tester.tap(find.byTooltip('下一章'));
            await _settle(tester);
          }
          final surfaces = tester
              .widgetList<EpubSurface>(find.byType(EpubSurface))
              .toList();
          expect(surfaces.first.window.start, firstChapter.start);
          expect(
            surfaces.every(
              (s) => s.window.start + s.window.text.length <= firstChapter.end,
            ),
            true,
          );
          await _capture(tester, capture, '${scratch.path}/chapter.png');
          await tester.tap(find.byTooltip('返回书架'));
          await _settle(tester);
          expect(
            (await store.readingState(id)).chapterOrdinal,
            firstChapter.ordinal,
          );
          await tester.tap(find.text('EPUB 章节验证'));
          await _settle(tester);
          expect(
            tester
                .widgetList<EpubSurface>(find.byType(EpubSurface))
                .first
                .window
                .start,
            firstChapter.start,
          );
          expect(tester.takeException(), isNull);
          await File('${scratch.path}/report.json').writeAsString(
            jsonEncode({
              'verified': true,
              'logicalChapters': chapters.length,
              'restoredChapter': firstChapter.ordinal,
              'sourceWindowPreserved': true,
            }),
          );
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          await store.close();
        }
      },
    );
  }
  testWidgets(
    '20M continuous chapter: cross-batch mouse selection, font reflow, middle restore',
    (tester) async {
      const fixture = String.fromEnvironment('BANDU_LARGE_FIXTURE');
      const output = String.fromEnvironment('BANDU_TEST_OUTPUT');
      final scratch = await (await Directory(output).create(recursive: true))
          .createTemp('continuous-v04-');
      final store = ReaderStore(File('${scratch.path}/reader.sqlite'));
      final capture = GlobalKey();
      var peak = ProcessInfo.currentRss;
      final timer = Timer.periodic(const Duration(milliseconds: 50), (_) {
        if (ProcessInfo.currentRss > peak) peak = ProcessInfo.currentRss;
      });
      try {
        final id = await store.addBook('2000 万字符连续章节', fixture);
        final imported = await IngestJob().run(
          fixture,
          (b) => store.addBlocks(id, b),
          (_) {},
        );
        await store.addChapters(id, [
          ChapterEntry('长章节', '', 0, imported.units),
        ]);
        await store.setState(id, 'ready');
        await tester.pumpWidget(
          RepaintBoundary(
            key: capture,
            child: BanduApp(store: store, library: scratch),
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('2000 万字符连续章节'));
        await _settle(tester);
        final firstWidget = tester
            .widgetList<EpubSurface>(find.byType(EpubSurface))
            .first;
        final firstState = tester.state<EpubSurfaceState>(
          find.byWidget(firstWidget),
        );
        final text = firstWidget.window.text.trimRight();
        final chars = text.characters.toList();
        final from =
            firstWidget.window.start +
            text.length -
            chars.skip(chars.length - 12).join().length;
        var scroll = tester
            .widget<CustomScrollView>(
              find.byKey(const ValueKey('chapter-scroll')),
            )
            .controller!;
        final point = firstState.pointForSource(from)!;
        scroll.jumpTo(
          (scroll.offset + point.dy - 200).clamp(
            scroll.position.minScrollExtent,
            scroll.position.maxScrollExtent,
          ),
        );
        await _settle(tester);
        var surfaces =
            tester.widgetList<EpubSurface>(find.byType(EpubSurface)).toList()
              ..sort((a, b) => a.window.start.compareTo(b.window.start));
        expect(surfaces.length, greaterThanOrEqualTo(2));
        final next = surfaces.firstWhere(
          (s) =>
              s.window.start >=
              firstWidget.window.start + firstWidget.window.text.length,
        );
        final nextText = next.window.text;
        final to =
            next.window.start +
            nextText.length -
            nextText.trimLeft().length +
            nextText.trimLeft().characters.take(12).toString().length;
        final nextState = tester.state<EpubSurfaceState>(find.byWidget(next));
        final a = firstState.pointForSource(from)! + const Offset(0, 10);
        final b = nextState.pointForSource(to)! + const Offset(0, 10);
        final gesture = await tester.startGesture(
          a,
          kind: ui.PointerDeviceKind.mouse,
        );
        await tester.pump(const Duration(milliseconds: 40));
        await gesture.moveTo(b);
        await tester.pump();
        await gesture.up();
        await _settle(tester);
        expect(find.text('原文 [$from, $to)'), findsOneWidget);
        await tester.tap(find.text('保存划线'));
        await _settle(tester);
        final saved = (await store.quotes(id)).single;
        expect(saved.start, from);
        expect(saved.end, to);
        expect(saved.text, (await store.selection(id, from, to)).text);
        await tester.tap(find.byTooltip('增大字号'));
        await _settle(tester);
        expect(find.text('原文 [$from, $to)'), findsOneWidget);
        await _capture(
          tester,
          capture,
          '${scratch.path}/cross-group-selection.png',
        );
        await tester.tap(find.byTooltip('返回书架'));
        await _settle(tester);
        final middle = imported.units ~/ 2;
        await store.saveReadingState(
          id,
          ReadingState(offset: middle, fontSize: 22, chapterOrdinal: 0),
        );
        await tester.tap(find.text('2000 万字符连续章节'));
        await _settle(tester);
        surfaces = tester
            .widgetList<EpubSurface>(find.byType(EpubSurface))
            .toList();
        expect(
          surfaces.any(
            (s) =>
                s.window.start <= middle &&
                s.window.start + s.window.text.length > middle,
          ),
          true,
        );
        expect(surfaces.length, lessThanOrEqualTo(5));
        scroll = tester
            .widget<CustomScrollView>(
              find.byKey(const ValueKey('chapter-scroll')),
            )
            .controller!;
        for (var i = 0; i < 8; i++) {
          scroll.jumpTo(
            (scroll.offset + 450).clamp(
              scroll.position.minScrollExtent,
              scroll.position.maxScrollExtent,
            ),
          );
          await _settle(tester);
        }
        final beforeBack = await store.readingState(id);
        await tester.tap(find.byTooltip('返回书架'));
        await _settle(tester);
        final afterBack = await store.readingState(id);
        expect(afterBack.offset, greaterThan(middle));
        expect(afterBack.offset, greaterThanOrEqualTo(beforeBack.offset));
        expect(tester.takeException(), isNull);
        await File('${scratch.path}/report.json').writeAsString(
          const JsonEncoder.withIndent('  ').convert({
            'verified': true,
            'units': imported.units,
            'blocks': imported.blocks,
            'selection': [from, to],
            'middleRestored': middle,
            'savedAfterScroll': afterBack.offset,
            'peakRssMiB': peak / 1048576,
            'liveGroups': tester
                .widgetList<EpubSurface>(find.byType(EpubSurface))
                .length,
          }),
        );
      } finally {
        timer.cancel();
        await tester.pumpWidget(const SizedBox.shrink());
        await store.close();
      }
    },
  );
}

Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 3; i++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
  await tester.pumpAndSettle(
    const Duration(milliseconds: 100),
    EnginePhase.sendSemanticsUpdate,
    const Duration(minutes: 2),
  );
}

Future<void> _capture(WidgetTester tester, GlobalKey key, String path) async {
  final render =
      key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
  final image = await render.toImage(pixelRatio: 1);
  final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
  await File(path).writeAsBytes(bytes!.buffer.asUint8List());
  image.dispose();
}
