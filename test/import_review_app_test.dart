import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/shelf_repository.dart';
import 'package:bandu_reader/main.dart';
import 'package:bandu_reader/ui/epub_surface.dart';
import 'package:bandu_reader/ui/import_analysis_prompt.dart';
import 'package:drift/native.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'helpers/import_review_driver.dart';
import 'helpers/picker_stub.dart';
import 'helpers/real_ui_wait.dart';
import 'reading_workflow_test.dart' show closeTestStore;

PlatformFile selected(String name, String body) => PlatformFile(
  name: name,
  size: utf8.encode(body).length,
  readStream: Stream.value(utf8.encode(body)),
);

Future<void> chooseType(WidgetTester tester, String label) async {
  await tester.ensureVisible(find.byKey(const ValueKey('import-content-type')));
  await tester.tap(find.byKey(const ValueKey('import-content-type')));
  await tester.pump(const Duration(milliseconds: 350));
  await tester.tap(find.text(label).last);
  await tester.pump(const Duration(milliseconds: 350));
}

void main() {
  const exported = '# 深度拆书报告\n\n普通导出重新导入后是独立报告。\n\n## 内容\n银狐留下的独立材料。';
  for (final choice in [null, 'comic', 'novel']) {
    testWidgets(
      'actual app import ${choice ?? 'recognized report'} only proposes novel analysis for novel metadata',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(1280, 800));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        final store = ReaderStore.forTest(NativeDatabase.memory());
        final root = (await tester.runAsync(
          () => Directory.systemTemp.createTemp('bandu-import-app-'),
        ))!;
        var requests = 0;
        FilePicker.platform = FixturePicker([selected('独立导出.md', exported)]);
        try {
          await tester.pumpWidget(
            BanduApp(
              store: store,
              library: Directory('${root.path}/originals'),
              container: root,
              requestFactory: () {
                requests++;
                throw StateError('Import must stay offline');
              },
            ),
          );
          await tester.pump();
          await tester.tap(find.text('导入'));
          await waitForImportReview(tester);
          expect(await tester.runAsync(store.books), isEmpty);
          expect(find.byType(ImportAnalysisPrompt), findsNothing);
          expect(requests, 0);
          if (choice != null) {
            await chooseType(tester, choice == 'comic' ? '漫画' : '小说');
            expect(importReviewReady(tester), false);
            await tester.tap(
              find.byKey(const ValueKey('import-preview-refresh')),
            );
            await waitForImportReview(tester);
          } else {
            expect(
              tester
                  .widget<Text>(
                    find.byKey(const ValueKey('import-resolved-type')),
                  )
                  .data,
              contains('独立报告'),
            );
          }
          await confirmImportReview(tester);
          await waitForRealUi(
            tester,
            () => find.byType(EpubSurface).evaluate().isNotEmpty,
          );
          final book = (await tester.runAsync(store.books))!.single;
          final entry = (await tester.runAsync(
            () => ShelfRepository(store, root).byId(book.id),
          ))!;
          expect(entry.contentType, choice ?? 'report');
          expect(book.kind, 'text');
          if (choice == 'novel') {
            await waitForRealUi(
              tester,
              () => find.byType(ImportAnalysisPrompt).evaluate().isNotEmpty,
            );
          } else {
            expect(find.byType(ImportAnalysisPrompt), findsNothing);
          }
          expect(
            await tester.runAsync(() => store.analysisJobs(book.id)),
            isEmpty,
          );
          expect((await tester.runAsync(store.usageTotals))!.attempts, 0);
          expect(requests, 0);
          expect(tester.takeException(), isNull);
        } finally {
          FilePicker.platform = FixturePicker(const []);
          await tester.pumpWidget(const SizedBox.shrink());
          await closeTestStore(tester, store);
          await tester.runAsync(() => root.delete(recursive: true));
        }
      },
    );
  }

  testWidgets(
    'app batch shared type and filters allow one override and prompt only that novel',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final store = ReaderStore.forTest(NativeDatabase.memory());
      final root = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('bandu-import-app-'),
      ))!;
      var requests = 0;
      FilePicker.platform = FixturePicker([
        selected('保留报告.txt', '第一章\n广告银狐的报告材料。'),
        selected('改为小说.txt', '第一章\n广告旅人的小说正文。'),
      ]);
      try {
        await tester.pumpWidget(
          BanduApp(
            store: store,
            library: Directory('${root.path}/originals'),
            container: root,
            requestFactory: () {
              requests++;
              throw StateError('Batch must stay offline');
            },
          ),
        );
        await tester.pump();
        await tester.tap(find.text('导入'));
        await waitForRealUi(
          tester,
          () => find
              .byKey(const ValueKey('import-batch-confirm'))
              .evaluate()
              .isNotEmpty,
        );
        expect(await tester.runAsync(store.books), isEmpty);
        await chooseType(tester, '独立报告');
        await tester.tap(find.text('文字过滤（0 条）'));
        await tester.pump(const Duration(milliseconds: 350));
        final rules = find.byKey(const ValueKey('import-filter-rules'));
        await tester.ensureVisible(rules);
        await tester.enterText(rules, '广告');
        await confirmImportBatch(tester);
        await waitForImportReview(tester, name: '保留报告.txt');
        expect(await tester.runAsync(store.books), isEmpty);
        expect(
          tester
              .widget<SelectableText>(
                find.byKey(const ValueKey('import-body-preview')),
              )
              .data,
          isNot(contains('广告')),
        );
        await confirmImportReview(tester);
        await waitForImportReview(tester, name: '改为小说.txt');
        expect((await tester.runAsync(store.books))!.length, 1);
        await chooseType(tester, '小说');
        await tester.tap(find.byKey(const ValueKey('import-preview-refresh')));
        await confirmImportReview(tester);
        await waitForRealUi(
          tester,
          () => find.text('导入结果').evaluate().isNotEmpty,
        );
        expect(find.text('成功 2 / 2 本'), findsOneWidget);
        final books = (await tester.runAsync(store.books))!;
        final report = books.singleWhere((b) => b.title == '保留报告');
        final novel = books.singleWhere((b) => b.title == '改为小说');
        for (final book in books) {
          expect(
            (await tester.runAsync(() => store.filterPolicy(book.id)))!
                .rules
                .single
                .text,
            '广告',
          );
          expect(
            await tester.runAsync(() => store.analysisJobs(book.id)),
            isEmpty,
          );
        }
        final shelf = ShelfRepository(store, root);
        expect(
          (await tester.runAsync(() => shelf.byId(report.id)))!.contentType,
          'report',
        );
        expect(
          (await tester.runAsync(() => shelf.byId(novel.id)))!.contentType,
          'novel',
        );
        await tester.tap(find.widgetWithText(TextButton, '关闭'));
        await waitForRealUi(
          tester,
          () => find
              .byKey(ValueKey('shelf-open-${report.id}'))
              .evaluate()
              .isNotEmpty,
        );
        await tester.tap(find.byKey(ValueKey('shelf-open-${report.id}')));
        await waitForRealUi(
          tester,
          () => find.byType(EpubSurface).evaluate().isNotEmpty,
        );
        expect(find.byType(ImportAnalysisPrompt), findsNothing);
        await tester.tap(find.byTooltip('返回书架'));
        await waitForRealUi(
          tester,
          () => find
              .byKey(ValueKey('shelf-open-${novel.id}'))
              .evaluate()
              .isNotEmpty,
        );
        await tester.tap(find.byKey(ValueKey('shelf-open-${novel.id}')));
        await waitForRealUi(
          tester,
          () => find.byType(ImportAnalysisPrompt).evaluate().isNotEmpty,
        );
        expect(requests, 0);
        expect((await tester.runAsync(store.usageTotals))!.attempts, 0);
        expect(tester.takeException(), isNull);
      } finally {
        FilePicker.platform = FixturePicker(const []);
        await tester.pumpWidget(const SizedBox.shrink());
        await closeTestStore(tester, store);
        await tester.runAsync(() => root.delete(recursive: true));
      }
    },
  );
}
