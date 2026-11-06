import 'dart:io';

import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/main.dart';
import 'package:bandu_reader/ui/analysis_page.dart';
import 'package:bandu_reader/ui/chapter_editor_page.dart';
import 'package:bandu_reader/ui/epub_surface.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'helpers/real_ui_wait.dart';
import 'ai_repository_test.dart' show MemoryVault;

void main() {
  testWidgets(
    'local chapter editor remains available after a failed analysis start',
    (tester) async {
      final store = ReaderStore.forTest(NativeDatabase.memory());
      late int book;
      await tester.runAsync(() async {
        book = await store.addBook('本地编辑入口', '/owned-synthetic.txt');
        await store.addBlocks(book, [const TextBlock(0, 0, '河边的旅人翻开旧地图。')]);
        await store.setState(book, 'ready');
      });
      try {
        await tester.pumpWidget(
          BanduApp(
            store: store,
            library: Directory.systemTemp,
            vault: MemoryVault(),
            requestFactory: () => throw StateError(
              'This local test cannot use a network transport',
            ),
          ),
        );
        await waitForRealUi(
          tester,
          () => find.text('本地编辑入口').evaluate().isNotEmpty,
        );
        await tester.tap(find.text('本地编辑入口'));
        await waitForRealUi(
          tester,
          () => find.byType(EpubSurface).evaluate().isNotEmpty,
        );
        await tester.tap(find.byTooltip('更多'));
        await tester.pumpAndSettle();
        await tester.ensureVisible(find.text('本书小说解析'));
        await tester.tap(find.text('本书小说解析'));
        await waitForRealUi(
          tester,
          () => find.byType(AnalysisPage).evaluate().isNotEmpty,
        );
        final controller = tester
            .widget<AnalysisPage>(find.byType(AnalysisPage))
            .controller;
        await tester.runAsync(() async {
          final job = await controller.prepare(
            await controller.estimate(book),
            mode: 'asRead',
          );
          await expectLater(controller.start(job), throwsStateError);
        });
        await tester.pageBack();
        await tester.pumpAndSettle();
        await tester.tap(find.byTooltip('更多'));
        await tester.pumpAndSettle();
        await tester.ensureVisible(find.text('手动编辑目录'));
        await tester.tap(find.text('手动编辑目录'));
        await waitForRealUi(
          tester,
          () =>
              find.byType(ChapterEditorPage).evaluate().isNotEmpty &&
              find.byType(LinearProgressIndicator).evaluate().isEmpty,
        );
        expect(find.text('第 1 节'), findsOneWidget);
        expect((await tester.runAsync(() => store.usageTotals()))!.attempts, 0);
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
        await tester.runAsync(store.close);
      }
    },
  );
}
