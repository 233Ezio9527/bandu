import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/data/book_import.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/main.dart';
import 'package:bandu_reader/ui/epub_surface.dart';
import 'package:bandu_reader/ui/chapter_sheet.dart';
import 'package:bandu_reader/ui/continuous_reader.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';

import '../epub_ingest_test.dart' show fixture;
import '../reading_workflow_test.dart' show settleDatabase;
import 'reveal_control.dart';
import 'real_ui_wait.dart';

Future<int> prepareNavigationBook(ReaderStore store, Directory root) async {
  debugPrint('EPUB navigation: preparing owned fixture');
  final file = await fixture(
    root,
    documents: [
      '<h1 id="opening">河岸开篇</h1><p>银狐说：<a href="#note" role="doc-noteref">查看注释</a>，然后沿河前行。</p>'
          '${List.generate(180, (i) => '<p>第 $i 段：石桥下流水平静，旅人停下来观察岸边的树木。</p>').join()}'
          '<h2 id="note">注释所在位置</h2><p>这是书中原有的注释文字。<a href="#opening">回到开篇</a></p>',
    ],
    manifestExtra: '<item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>',
    assets: {
      'OEBPS/nav.xhtml': utf8.encode(
        '<html xmlns:epub="http://www.idpf.org/2007/ops"><body><nav epub:type="toc"><ol><li><span>第一部分</span><ol><li><a href="Text/第0.xhtml#opening">河岸开篇</a></li><li><a href="Text/第0.xhtml#note">注释所在位置</a></li><li><a href="Text/第0.xhtml#missing">失效链接</a></li></ol></li></ol></nav></body></html>',
      ),
    },
  );
  final result = await BookImportJob(
    store,
    Directory('${root.path}/managed/originals'),
  ).run('书内导航样本.epub', file.openRead());
  expect(result.status, BookImportStatus.imported);
  debugPrint('EPUB navigation: fixture imported');
  return result.bookId!;
}

Offset textPoint(WidgetTester tester, String needle) {
  final paragraph = tester
      .renderObjectList<RenderParagraph>(find.byType(RichText))
      .firstWhere((p) => p.text.toPlainText().contains(needle));
  final i = paragraph.text.toPlainText().indexOf(needle);
  final boxes = paragraph.getBoxesForSelection(
    TextSelection(baseOffset: i, extentOffset: i + needle.length),
  );
  expect(boxes, isNotEmpty);
  return paragraph.localToGlobal(boxes.first.toRect().center);
}

/// A short landscape viewport can clip a link even though its paragraph is
/// mounted. Scroll the actual source and hit a real glyph box after layout.
Future<Offset> revealTextPoint(WidgetTester tester, String needle) async {
  final text = find
      .descendant(
        of: find.byType(ContinuousReader),
        matching: find.byWidgetPredicate(
          (widget) =>
              widget is RichText && widget.text.toPlainText().contains(needle),
        ),
      )
      .first;
  await waitForRealUi(tester, () => text.evaluate().isNotEmpty);
  await Scrollable.ensureVisible(tester.element(text), alignment: .1);
  await tester.pumpAndSettle();
  final paragraph = tester.renderObject<RenderParagraph>(text);
  final index = paragraph.text.toPlainText().indexOf(needle);
  final viewport = tester.getRect(find.byType(ContinuousReader));
  final reader = tester.widget<ContinuousReader>(find.byType(ContinuousReader));
  final covered = reader.occlusions?.call() ?? const <Rect>[];
  for (final box in paragraph.getBoxesForSelection(
    TextSelection(baseOffset: index, extentOffset: index + needle.length),
  )) {
    final point = paragraph.localToGlobal(box.toRect().center);
    if (viewport.contains(point) &&
        !covered.any((rect) => rect.contains(point))) {
      final hit = tester.hitTestOnBinding(point);
      if (hit.path.any((entry) => identical(entry.target, paragraph))) {
        return point;
      }
    }
  }
  fail('The source link "$needle" has no unobscured, hit-testable glyph');
}

Future<void> navigationScenario(
  WidgetTester tester,
  ReaderStore store,
  Directory root,
  int book, {
  Future<void> Function(String)? capture,
  GlobalKey? captureKey,
}) async {
  debugPrint('EPUB navigation: opening reader');
  await tester.pumpWidget(
    RepaintBoundary(
      key: captureKey,
      child: BanduApp(store: store, library: Directory('${root.path}/managed')),
    ),
  );
  await settleDatabase(tester);
  await revealControl(tester, find.text('书内导航样本'));
  await tester.tap(find.text('书内导航样本'));
  await settleDatabase(tester);
  expect(find.byType(EpubSurface), findsWidgets);
  debugPrint('EPUB navigation: reader mounted');
  await tester.tap(find.byTooltip('章节目录'));
  await settleDatabase(tester);
  expect(find.text('原书目录'), findsOneWidget);
  expect(find.text('第一部分'), findsOneWidget);
  await capture?.call('hierarchical-directory');
  await tester.tap(find.byTooltip('关闭目录'));
  await settleDatabase(tester);
  await tester.tapAt(await revealTextPoint(tester, '查看注释'));
  await waitForRealUi(
    tester,
    () =>
        find.text('返回跳转前').evaluate().isNotEmpty &&
        tester
            .widgetList<EpubSurface>(find.byType(EpubSurface))
            .any((surface) => surface.window.text.contains('这是书中原有的注释文字')),
  );
  expect(find.text('返回跳转前'), findsOneWidget);
  debugPrint('EPUB navigation: destination opened');
  final bodies = tester.widgetList<EpubSurface>(find.byType(EpubSurface));
  expect(bodies.any((w) => w.window.text.contains('这是书中原有的注释文字')), true);
  await capture?.call('note-destination');
  await tester.tap(find.text('返回跳转前'));
  await settleDatabase(tester);
  expect(find.text('返回跳转前'), findsNothing);
  expect(
    tester
        .widgetList<EpubSurface>(find.byType(EpubSurface))
        .any((w) => w.window.text.contains('查看注释')),
    true,
  );
  await capture?.call('returned-to-reading');
  debugPrint('EPUB navigation: returned; checking source and read ranges');
  final original = (await tester.runAsync(store.books))!.single;
  final before = (await tester.runAsync(() => store.readingState(book)))!;
  await tester.tap(find.byTooltip('章节目录'));
  await settleDatabase(tester);
  final broken = find.byKey(const ValueKey('epub-nav-3'));
  await tester.scrollUntilVisible(
    broken,
    100,
    scrollable: find
        .descendant(
          of: find.byType(ChapterSheet),
          matching: find.byType(Scrollable),
        )
        .first,
  );
  await tester.pumpAndSettle();
  await tester.ensureVisible(broken);
  await tester.pumpAndSettle();
  expect(broken.hitTestable(), findsOneWidget);
  await tester.tap(find.byKey(const ValueKey('epub-nav-3')));
  await settleDatabase(tester);
  expect(find.textContaining('未找到该书内位置'), findsOneWidget);
  expect(
    (await tester.runAsync(() => store.readingState(book)))!.offset,
    (before.offset).clamp(0, original.units),
  );
  // Jumping across the book must not turn the skipped central text into read.
  final scope = (await tester.runAsync(() => store.readStatistics(book)))!;
  expect(scope.units, lessThan(original.units ~/ 2));
  expect(tester.takeException(), isNull);
  debugPrint('EPUB navigation: checks complete');
}
