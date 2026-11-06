import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:bandu_reader/core/ingest_worker.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/chapter_rules.dart';
import 'package:bandu_reader/data/library_backup.dart';
import 'package:bandu_reader/main.dart';
import 'package:bandu_reader/ui/epub_surface.dart';
import 'package:bandu_reader/ui/text_filter_library.dart';
import 'package:bandu_reader/ui/chapter_rules_page.dart';
import 'package:bandu_reader/ui/reading_history_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  WidgetController.hitTestWarningShouldBeFatal = true;
  testWidgets(
    '20M real reader: shared templates, 3k default sections, directory undo, progress, history and full backup',
    (tester) async {
      const output = String.fromEnvironment('BANDU_TEST_OUTPUT');
      final scratch = await (await Directory(output).create(recursive: true))
          .createTemp('navigation-v016-');
      final store = ReaderStore(File('${scratch.path}/reader.sqlite')),
          capture = GlobalKey();
      Future<void> stage(String value) async {
        debugPrint('v016 stage: $value');
        await File('${scratch.path}/stage.txt')
            .writeAsString(value, flush: true);
      }

      Future<void> menu(String text) async {
        await tester.tap(find.byTooltip('更多'));
        await settle(tester);
        await reveal(tester, find.text(text));
        await tester.tap(find.text(text));
        await settle(tester);
      }

      Future<int> chapterCount(int id) async =>
          (await store
                  .customSelect(
                    'SELECT count(*) n FROM chapters WHERE book_id=$id',
                  )
                  .getSingle())
              .read<int>('n');
      tester.testTextInput.register();
      try {
        await stage('generating and ingesting isolated 20M source');
        final original = File('${scratch.path}/originals/navigation-20m.txt');
        await original.parent.create(recursive: true);
        const line = '银狐广告链接守着石桥，林舟广告链接沿小路归来。\n\n';
        final chunk = line * 1000, sink = original.openWrite();
        var units = 0;
        while (units + chunk.length <= 20000000) {
          sink.write(chunk);
          units += chunk.length;
        }
        sink.write('尾' * (20000000 - units));
        await sink.close();
        units = 20000000;
        const title = '2000 万字符 · 导航与模板';
        final book = await store.addBook(title, original.path);
        await IngestJob().run(
          original.path,
          (rows) => store.addBlocks(book, rows),
          (_) {},
        );
        await store.setState(book, 'ready');
        final rawPrefix = await store.selection(book, 0, 200);
        await tester.pumpWidget(
          RepaintBoundary(
            key: capture,
            child: BanduApp(
              store: store,
              library: Directory('${scratch.path}/originals'),
              container: scratch,
            ),
          ),
        );
        await until(tester, () async => find.text(title).evaluate().isNotEmpty);
        await tester.tap(find.text(title));
        final watch = Stopwatch()..start();
        await until(
          tester,
          () async => find.byType(EpubSurface).evaluate().isNotEmpty,
        );
        watch.stop();
        await settle(tester);
        final initialCount = await chapterCount(book);
        expect(initialCount, inInclusiveRange(6000, 8000));
        await stage('saving a shared filter template from an unapplied draft');
        await menu('本书过滤库');
        await until(
          tester,
          () async =>
              find.byKey(const ValueKey('filter-text')).evaluate().isNotEmpty,
        );
        await tester.enterText(
          find.byKey(const ValueKey('filter-text')),
          '广告链接',
        );
        await tester.tap(find.text('添加到过滤库'));
        await settle(tester);
        await tester.tap(find.byTooltip('通用过滤模板'));
        await settle(tester);
        await tester.tap(find.text('将当前草稿保存为模板'));
        await settle(tester);
        await tester.enterText(find.byType(TextField), '通用广告');
        await tester.tap(find.widgetWithText(FilledButton, '保存模板'));
        await until(tester, () => store.hasRuleTemplate('filters', '通用广告'));
        await settle(tester);
        expect((await store.filterPolicy(book)).rules, isEmpty);
        await tester.pageBack();
        await settle(tester);
        await reveal(tester, find.text('预览全书命中'));
        await tester.tap(find.text('预览全书命中'));
        await until(tester, () async => find.text('取消预览').evaluate().isEmpty);
        await settle(tester);
        await reveal(tester, find.text('保存并应用过滤'));
        await tester.tap(find.text('保存并应用过滤'));
        await until(
          tester,
          () async =>
              find.byType(TextFilterLibrary).evaluate().isEmpty &&
              find.byType(EpubSurface).evaluate().isNotEmpty,
        );
        await settle(tester);
        final filtered = await store.selection(book, 0, 200);
        expect(filtered.text, rawPrefix.text);
        expect(filtered.displayText.contains('广告链接'), false);

        await stage(
          'changing fallback length through preview then undoing the directory',
        );
        await menu('本书章节规则');
        await until(
          tester,
          () async => find
              .byKey(const ValueKey('chapter-segment-units'))
              .evaluate()
              .isNotEmpty,
        );
        await reveal(
          tester,
          find.byKey(const ValueKey('chapter-segment-units')),
        );
        await tester.enterText(
          find.byKey(const ValueKey('chapter-segment-units')),
          '6000',
        );
        await reveal(tester, find.text('预览章节'));
        await tester.tap(find.text('预览章节'));
        await until(
          tester,
          () async => find.text('应用本次预览').evaluate().isNotEmpty,
        );
        await reveal(tester, find.text('应用本次预览'));
        await tester.tap(find.text('应用本次预览'));
        await settle(tester);
        await tester.tap(find.text('确认应用'));
        await until(
          tester,
          () async => find.byType(ChapterRulesPage).evaluate().isEmpty,
        );
        await settle(tester);
        final changedCount = await chapterCount(book);
        expect(changedCount, lessThan(initialCount));
        expect(await store.hasChapterUndo(book), true);
        await menu('本书章节规则');
        await until(
          tester,
          () async => find.byTooltip('撤销上次目录更改').evaluate().isNotEmpty,
        );
        await tester.tap(find.byTooltip('撤销上次目录更改'));
        await settle(tester);
        await tester.tap(find.widgetWithText(FilledButton, '恢复目录'));
        await until(
          tester,
          () async => find.byType(ChapterRulesPage).evaluate().isEmpty,
        );
        await settle(tester);
        expect(await chapterCount(book), initialCount);
        expect(await store.hasChapterUndo(book), false);
        await captureImage(capture, '${scratch.path}/reader.png');

        await stage(
          'progress jumps and prior history return without reading the gap',
        );
        await menu('跳转阅读进度');
        await until(
          tester,
          () async => find
              .byKey(const ValueKey('progress-percent'))
              .evaluate()
              .isNotEmpty,
        );
        await tester.enterText(
          find.byKey(const ValueKey('progress-percent')),
          '75',
        );
        await tester.tap(find.widgetWithText(FilledButton, '跳转'));
        await until(
          tester,
          () async => (await store.readingState(book)).offset > units * .70,
        );
        await settle(tester);
        final later = (await store.readingState(book)).offset;
        expect(later, closeTo(units * .75, 2000));
        expect(
          await store.readRanges(book, units ~/ 2, units ~/ 2 + 100),
          isEmpty,
        );
        await menu('阅读历史');
        await until(
          tester,
          () async =>
              find.byType(ReadingHistoryPage).evaluate().isNotEmpty &&
              find.widgetWithText(ListTile, title).evaluate().length >= 2,
        );
        await captureImage(capture, '${scratch.path}/history.png');
        final old = find.widgetWithText(ListTile, title).last;
        await reveal(tester, old);
        await tester.tap(old);
        await until(
          tester,
          () async =>
              find.byType(ReadingHistoryPage).evaluate().isEmpty &&
              (await store.readingState(book)).offset < 1000,
        );
        await settle(tester);
        expect(
          await store.readRanges(book, units ~/ 2, units ~/ 2 + 100),
          isEmpty,
        );
        final visits = await store.readingVisits(bookId: book);
        expect(visits.length, greaterThanOrEqualTo(3));
        expect(
          (await store.ruleTemplates('filters')).single.filters.single.text,
          '广告链接',
        );
        await tester.pumpWidget(const SizedBox.shrink());
        await settle(tester);
        await store.waitForRecall(book);

        await stage(
          'full backup and restored templates, history, source and filter checks',
        );
        final backup = LibraryBackup(store, scratch, scratch);
        final archive = await backup.create(
          Directory('${scratch.path}/backup-work'),
        );
        final preview = await backup.inspect(archive);
        final restored = ReaderStore(
          File('${preview.directory}/reader.sqlite'),
        );
        try {
          expect(
            (await restored.readingVisits(bookId: book)).length,
            visits.length,
          );
          expect(
            (await restored.ruleTemplates('filters'))
                .single
                .filters
                .single
                .text,
            '广告链接',
          );
          expect((await restored.filterPolicy(book)).rules.single.text, '广告链接');
          expect((await restored.selection(book, 0, 200)).text, rawPrefix.text);
          expect(
            (await restored
                    .customSelect('SELECT count(*) n FROM chapters')
                    .getSingle())
                .read<int>('n'),
            initialCount,
          );
          expect(
            await restored.customSelect('PRAGMA foreign_key_check').get(),
            isEmpty,
          );
        } finally {
          await restored.close();
        }
        await File('${scratch.path}/report.json').writeAsString(
          const JsonEncoder.withIndent('  ').convert({
            'verified': true,
            'units': units,
            'initialSections': initialCount,
            'largerSections': changedCount,
            'initialOpenMilliseconds': watch.elapsedMilliseconds,
            'templateDraftDidNotAutoApply': true,
            'undoRestoredDirectory': true,
            'historyVisits': visits.length,
            'unreadGapPreserved': true,
            'realRequests': 0,
            'backupBytes': await archive.length(),
            'schema': preview.metadata['schema'],
            'mode': 'Windows Profile software rendering',
            'rssMiB': ProcessInfo.currentRss / 1048576,
            'peakRssMiB': ProcessInfo.maxRss / 1048576,
          }),
        );
        await stage('verified');
      } catch (error) {
        await File('${scratch.path}/error.txt').writeAsString('$error');
        try {
          await captureImage(capture, '${scratch.path}/error.png');
        } catch (_) {}
        throw StateError(
          'Native navigation workflow failed; see ${scratch.path}/error.txt',
        );
      } finally {
        tester.testTextInput.unregister();
        await tester.pumpWidget(const SizedBox.shrink());
        await settle(tester);
        await store.close();
      }
    },
  );
}

Future<void> settle(WidgetTester tester) async {
  for (var i = 0; i < 5; i++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
}

Future<void> until(
  WidgetTester tester,
  Future<bool> Function() condition,
) async {
  final watch = Stopwatch()..start();
  while (watch.elapsed < const Duration(seconds: 60)) {
    await tester.pump(const Duration(milliseconds: 250));
    if (await condition()) return;
  }
  throw StateError('Native navigation workflow timed out');
}

Future<void> reveal(WidgetTester tester, Finder target) async {
  if (target.evaluate().isEmpty) {
    final list = find.byType(ListView).first;
    final scroll = find
        .descendant(of: list, matching: find.byType(Scrollable))
        .first;
    await tester.scrollUntilVisible(
      target,
      200,
      scrollable: scroll,
      maxScrolls: 35,
    );
  }
  await tester.ensureVisible(target);
  await settle(tester);
  if (target.hitTestable().evaluate().isEmpty) {
    throw StateError('Native control is not visible');
  }
}

Future<void> captureImage(GlobalKey key, String path) async {
  final box = key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
  final image = await box.toImage(pixelRatio: 1);
  final bytes = (await image.toByteData(format: ui.ImageByteFormat.png))!;
  await File(path).writeAsBytes(bytes.buffer.asUint8List());
  image.dispose();
}
