import 'dart:io';

import 'package:bandu_reader/core/text_filter_policy.dart';
import 'package:bandu_reader/data/import_review.dart';
import 'package:bandu_reader/ui/import_review_dialog.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

Future<void> waitForReview(WidgetTester tester, bool Function() ready) async {
  for (var i = 0; i < 300; i++) {
    await tester.pump(const Duration(milliseconds: 30));
    if (ready()) return;
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 20)),
    );
  }
  throw TestFailure('Import preview did not reach the expected state');
}

bool confirmEnabled(WidgetTester tester) =>
    tester
        .widget<FilledButton>(
          find.byKey(const ValueKey('import-review-confirm')),
        )
        .onPressed !=
    null;

Widget host(Future<void> Function(BuildContext) open) => MaterialApp(
  home: Scaffold(
    body: Builder(
      builder: (context) =>
          TextButton(onPressed: () => open(context), child: const Text('打开')),
    ),
  ),
);

void main() {
  for (final background in [false, true]) {
    testWidgets(
      'running preview stops and joins before return on ${background ? 'background' : 'external cancellation'}',
      (tester) async {
        late Directory temp;
        late File original;
        await tester.runAsync(() async {
          temp = await Directory.systemTemp.createTemp('bandu-import-ui-');
          original = await File('${temp.path}/book.txt')
              .writeAsString('正文内容\n' * 200000);
        });
        var external = false, returned = false;
        ImportReviewSettings? result;
        try {
          await tester.pumpWidget(
            host((context) async {
              result = await showImportReview(
                context,
                original,
                'book.txt',
                const ImportReviewSettings(),
                cancelled: () => external,
              );
              returned = true;
            }),
          );
          await tester.tap(find.text('打开'));
          await tester.pump();
          expect(confirmEnabled(tester), false);
          expect(returned, false);
          await waitForReview(
            tester,
            () => find
                .byKey(const ValueKey('import-preview-progress'))
                .evaluate()
                .any(
                  (element) => (element.widget as Text).data!.startsWith('已检查'),
                ),
          );
          expect(confirmEnabled(tester), false);
          if (background) {
            tester.binding.handleAppLifecycleStateChanged(
              AppLifecycleState.inactive,
            );
          } else {
            external = true;
            await tester.pump(const Duration(milliseconds: 120));
          }
          await waitForReview(tester, () => returned);
          await tester.pumpAndSettle();
          expect(result, isNull);
          expect(find.byType(ImportReviewDialog), findsNothing);
          await tester.runAsync(() => original.delete());
          expect(tester.takeException(), isNull);
        } finally {
          if (background) {
            tester.binding.handleAppLifecycleStateChanged(
              AppLifecycleState.resumed,
            );
          }
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.runAsync(() => temp.delete(recursive: true));
        }
      },
    );
  }
  for (final size in [
    const Size(320, 568),
    const Size(393, 852),
    const Size(852, 393),
    const Size(1280, 800),
  ]) {
    testWidgets(
      'bounded review fits $size and returns automatic choice unchanged',
      (tester) async {
        await tester.binding.setSurfaceSize(size);
        addTearDown(() => tester.binding.setSurfaceSize(null));
        late Directory temp;
        late File original;
        await tester.runAsync(() async {
          temp = await Directory.systemTemp.createTemp('bandu-import-ui-');
          original = await File('${temp.path}/book.txt')
              .writeAsString('第一章 出发\n广告文字。银狐走过桥边。\n第二章 远方\n明天再走。');
        });
        ImportReviewSettings? result;
        try {
          await tester.pumpWidget(
            host((context) async {
              result = await showImportReview(
                context,
                original,
                '用于检查很长文件名的小说章节与过滤预览.txt',
                const ImportReviewSettings(
                  filterRules: [TextFilterRule('广告文字。')],
                ),
              );
            }),
          );
          await tester.tap(find.text('打开'));
          await tester.pump();
          expect(confirmEnabled(tester), isFalse);
          await waitForReview(tester, () => confirmEnabled(tester));
          final body = find.byKey(const ValueKey('import-body-preview'));
          expect(tester.widget<SelectableText>(body).data, contains('银狐走过桥边'));
          expect(
            tester.widget<SelectableText>(body).data,
            isNot(contains('广告文字')),
          );
          await tester.ensureVisible(find.text('原始正文'));
          await tester.tap(find.text('原始正文'));
          await tester.pump();
          expect(tester.widget<SelectableText>(body).data, contains('广告文字。'));
          expect(tester.takeException(), isNull);
          await tester.tap(find.byKey(const ValueKey('import-review-confirm')));
          await tester.pumpAndSettle();
          expect(result, isNotNull);
          expect(result!.contentType, isNull);
          expect(result!.overrideFilters, isFalse);
          expect(result!.filterRules.single.text, '广告文字。');
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.runAsync(() => temp.delete(recursive: true));
        }
      },
    );
  }

  testWidgets(
    'per-book changes require fresh filter preview and do not mutate shared defaults',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(800, 1000));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      late Directory temp;
      late File original;
      await tester.runAsync(() async {
        temp = await Directory.systemTemp.createTemp('bandu-import-ui-');
        original = await File('${temp.path}/book.txt')
            .writeAsString('第一章\nadvertisement body');
      });
      const defaults = ImportReviewSettings(contentType: 'report');
      ImportReviewSettings? result;
      try {
        await tester.pumpWidget(
          host((context) async {
            result = await showImportReview(
              context,
              original,
              'book.txt',
              defaults,
            );
          }),
        );
        await tester.tap(find.text('打开'));
        await tester.pump();
        await waitForReview(tester, () => confirmEnabled(tester));
        await tester.tap(find.byKey(const ValueKey('import-content-type')));
        await tester.pumpAndSettle();
        await tester.tap(find.text('小说').last);
        await tester.pumpAndSettle();
        expect(confirmEnabled(tester), isFalse);
        await tester.ensureVisible(find.text('文字过滤（0 条）'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('文字过滤（0 条）'));
        await tester.pumpAndSettle();
        final field = find.byKey(const ValueKey('import-filter-rules'));
        await tester.ensureVisible(field);
        await tester.enterText(field, 'advertisement');
        await tester.pump();
        await tester.tap(find.byKey(const ValueKey('import-preview-refresh')));
        await waitForReview(tester, () => confirmEnabled(tester));
        expect(
          tester
              .widget<SelectableText>(
                find.byKey(const ValueKey('import-body-preview')),
              )
              .data,
          isNot(contains('advertisement')),
        );
        await tester.tap(find.byKey(const ValueKey('import-review-confirm')));
        await tester.pumpAndSettle();
        expect(result!.contentType, 'novel');
        expect(result!.overrideFilters, isTrue);
        expect(result!.filterRules.single.text, 'advertisement');
        expect(defaults.contentType, 'report');
        expect(defaults.filterRules, isEmpty);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.runAsync(() => temp.delete(recursive: true));
      }
    },
  );

  testWidgets(
    'batch shared settings explicitly allow direct import, and cancel returns no settings',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(393, 852));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      ImportReviewSettings? result;
      await tester.pumpWidget(
        host((context) async {
          result = await showImportBatchSettings(context, [
            'a.txt',
            'b.epub',
            'c.pdf',
          ]);
        }),
      );
      await tester.tap(find.text('打开'));
      await tester.pumpAndSettle();
      final each = find.byKey(const ValueKey('import-review-each'));
      await tester.ensureVisible(each);
      await tester.tap(each);
      await tester.tap(find.byKey(const ValueKey('import-batch-confirm')));
      await tester.pumpAndSettle();
      expect(result!.reviewEachFile, isFalse);
      expect(result!.contentType, isNull);
      expect(result!.overrideFilters, isFalse);
      await tester.tap(find.text('打开'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('取消本批导入'));
      await tester.pumpAndSettle();
      expect(result, isNull);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('skip while preview is running closes without an import choice', (
    tester,
  ) async {
    late Directory temp;
    late File original;
    await tester.runAsync(() async {
      temp = await Directory.systemTemp.createTemp('bandu-import-ui-');
      original = await File('${temp.path}/book.txt')
          .writeAsString('正文内容\n' * 200000);
    });
    var returned = false;
    ImportReviewSettings? result;
    try {
      await tester.pumpWidget(
        host((context) async {
          result = await showImportReview(
            context,
            original,
            'book.txt',
            const ImportReviewSettings(),
          );
          returned = true;
        }),
      );
      await tester.tap(find.text('打开'));
      await tester.pump();
      await tester.tap(find.text('跳过此文件'));
      await waitForReview(tester, () => returned);
      await tester.pumpAndSettle();
      expect(result, isNull);
      expect(find.byType(ImportReviewDialog), findsNothing);
      expect(tester.takeException(), isNull);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(() => temp.delete(recursive: true));
    }
  });
}
