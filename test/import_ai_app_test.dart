import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/main.dart';
import 'package:bandu_reader/ui/epub_surface.dart';
import 'package:drift/native.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'helpers/import_review_driver.dart';
import 'helpers/picker_stub.dart';
import 'helpers/real_ui_wait.dart';
import 'reading_workflow_test.dart' show closeTestStore;

Future<void> choose(WidgetTester tester, String key, String text) async {
  final field = find.byKey(ValueKey(key));
  await tester.ensureVisible(field);
  await tester.tap(field);
  await tester.pump(const Duration(milliseconds: 350));
  await tester.tap(find.text(text).last);
  await tester.pump(const Duration(milliseconds: 350));
}

void main() {
  WidgetController.hitTestWarningShouldBeFatal = true;
  testWidgets(
    'batch API/full settings allow one precommit override and no paid work',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final store = ReaderStore.forTest(NativeDatabase.memory());
      final ai = AiRepository(store);
      final root = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('bandu-import-ai-app-'),
      ))!;
      var requests = 0;
      await tester.runAsync(() async {
        for (final id in ['default', 'chosen']) {
          await ai.saveProfile(
            ApiProfile(
              id: id,
              name: id == 'default' ? '默认接口' : '专用接口',
              baseUrl: 'https://example.invalid',
              model: 'synthetic',
              isDefault: id == 'default',
            ),
          );
        }
      });
      FilePicker.platform = FixturePicker([
        for (final name in ['单本覆盖.txt', '沿用批量.txt'])
          PlatformFile(
            name: name,
            size: utf8.encode('第一章\n$name 的合成原文。').length,
            readStream: Stream.value(utf8.encode('第一章\n$name 的合成原文。')),
          ),
      ]);
      try {
        await tester.pumpWidget(
          BanduApp(
            store: store,
            library: Directory('${root.path}/originals'),
            container: root,
            requestFactory: () {
              requests++;
              throw StateError('Import choices must stay offline');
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
        await choose(tester, 'import-api-profile', '专用接口');
        await choose(tester, 'import-analysis-mode', '全文预解析：导入后先查看估算');
        await confirmImportBatch(tester);
        await waitForImportReview(tester, name: '单本覆盖.txt');
        expect(await tester.runAsync(store.books), isEmpty);
        await choose(tester, 'import-api-profile', '默认接口');
        await choose(tester, 'import-analysis-mode', '暂不做 AI 解析');
        expect(importReviewReady(tester), false);
        await tester.tap(find.byKey(const ValueKey('import-preview-refresh')));
        await confirmImportReview(tester);
        await waitForImportReview(tester, name: '沿用批量.txt');
        expect(
          tester
              .widget<DropdownButtonFormField<String>>(
                find.byKey(const ValueKey('import-api-profile')),
              )
              .initialValue,
          'chosen',
        );
        expect(
          tester
              .widget<DropdownButtonFormField<String>>(
                find.byKey(const ValueKey('import-analysis-mode')),
              )
              .initialValue,
          'full',
        );
        await confirmImportReview(tester);
        await waitForRealUi(
          tester,
          () => find.text('导入结果').evaluate().isNotEmpty,
        );
        final books = (await tester.runAsync(store.books))!;
        expect(books.length, 2);
        final one = books.singleWhere((b) => b.title == '单本覆盖');
        final two = books.singleWhere((b) => b.title == '沿用批量');
        expect(
          (await tester.runAsync(() => ai.settings(one.id)))!.profileId,
          'default',
        );
        expect(
          (await tester.runAsync(() => store.analysisOptions(one.id)))!.mode,
          'none',
        );
        expect(
          (await tester.runAsync(() => ai.settings(two.id)))!.profileId,
          'chosen',
        );
        expect(
          (await tester.runAsync(() => store.analysisOptions(two.id)))!.mode,
          'full',
        );
        await tester.tap(find.widgetWithText(TextButton, '关闭'));
        await waitForRealUi(
          tester,
          () => find
              .byKey(ValueKey('shelf-open-${two.id}'))
              .evaluate()
              .isNotEmpty,
        );
        await tester.tap(find.byKey(ValueKey('shelf-open-${two.id}')));
        await waitForRealUi(
          tester,
          () =>
              find.byType(EpubSurface).evaluate().isNotEmpty &&
              find.text('查看全文估算').evaluate().isNotEmpty,
        );
        expect(find.textContaining('单独确认后才会使用 AI'), findsOneWidget);
        for (final book in books) {
          expect(
            await tester.runAsync(() => store.analysisJobs(book.id)),
            isEmpty,
          );
        }
        expect((await tester.runAsync(store.usageTotals))!.attempts, 0);
        expect(requests, 0);
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await closeTestStore(tester, store);
      }
    },
  );
}
