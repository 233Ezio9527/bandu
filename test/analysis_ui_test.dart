import 'package:bandu_reader/ai/key_vault.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/ai/work_coordinator.dart';
import 'package:bandu_reader/analysis/controller.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/ui/analysis_page.dart';
import 'package:bandu_reader/ui/analysis_results_page.dart';
import 'package:crypto/crypto.dart';

import 'dart:convert';

import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'helpers/real_ui_wait.dart';

class _Vault implements KeyVault {
  @override
  Future<String?> read(String id) async => null;
  @override
  Future<void> write(String id, String value) async {}
  @override
  Future<void> delete(String id) async {}
}

Future<void> reveal(WidgetTester tester, Finder target) async {
  await tester.scrollUntilVisible(
    target,
    150,
    scrollable: find
        .descendant(
          of: find.byType(ListView).first,
          matching: find.byType(Scrollable),
        )
        .first,
    maxScrolls: 40,
  );
  await tester.pumpAndSettle();
  await tester.ensureVisible(target);
  await tester.pumpAndSettle();
  expect(target.hitTestable(), findsOneWidget);
}

void main() {
  for (final size in [
    const Size(393, 852),
    const Size(852, 393),
    const Size(800, 1280),
    const Size(1280, 800),
  ]) {
    testWidgets(
      'analysis estimates without API and creates a paused task at $size',
      (tester) async {
        await tester.binding.setSurfaceSize(size);
        addTearDown(() => tester.binding.setSurfaceSize(null));
        final store = ReaderStore.forTest(NativeDatabase.memory());
        final controller = AnalysisController(
          AiRepository(store),
          _Vault(),
          coordinator: AiWorkCoordinator(),
        );
        addTearDown(() async {
          controller.dispose();
          await store.close();
        });
        final book = (await tester.runAsync(() async {
          final id = await store.addBook('界面测试', '/mock.txt');
          await store.addBlocks(id, [const TextBlock(0, 0, '小狗沿河行走。')]);
          await store.setState(id, 'ready');
          return id;
        }))!;
        await tester.pumpWidget(
          MaterialApp(
            theme: ThemeData(platform: TargetPlatform.android),
            home: AnalysisPage(
              controller: controller,
              bookId: book,
              onResults: (_) {},
            ),
          ),
        );
        await waitForRealUi(
          tester,
          () => find.byType(ListView).evaluate().isNotEmpty,
        );
        final estimate = find.widgetWithText(FilledButton, '本地统计与用量估算');
        await reveal(tester, estimate);
        expect(tester.widget<FilledButton>(estimate).onPressed, isNotNull);
        await tester.tap(estimate);
        await waitForRealUi(
          tester,
          () => !controller.preparing && controller.notice == '正在本地统计，不请求 AI',
        );
        final prepare = find.widgetWithText(FilledButton, '创建解析任务（暂不请求 AI）');
        await reveal(tester, prepare);
        await tester.tap(prepare);
        await waitForRealUi(
          tester,
          () => find.textContaining('#1 · 随阅读解析 · 已暂停').evaluate().isNotEmpty,
        );
        expect((await tester.runAsync(() => store.usageTotals()))!.attempts, 0);
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
      },
    );
  }

  testWidgets(
    'unread results and partial outputs stay hidden; scope tightening folds previously visible material',
    (tester) async {
      final store = ReaderStore.forTest(NativeDatabase.memory());
      final controller = AnalysisController(
        AiRepository(store),
        _Vault(),
        coordinator: AiWorkCoordinator(),
      );
      final scope = ValueNotifier(0);
      var allowed = false;
      addTearDown(() async {
        scope.dispose();
        controller.dispose();
        await store.close();
      });
      final job = (await tester.runAsync(() async {
        final book = await store.addBook('防剧透', '/mock.txt');
        const text = '人物最后成为国王。';
        await store.addBlocks(book, [const TextBlock(0, 0, text)]);
        await store.setState(book, 'ready');
        final estimate = await controller.estimate(book),
            id = await controller.prepare(estimate, mode: 'full');
        final segment = (await store.nextAnalysisSegment(id, full: true))!;
        final output = await store.createAnalysisOutput(
          segment.id,
          sha256.convert(utf8.encode('input')).toString(),
          {
            'bookId': book,
            'start': 0,
            'end': text.length,
            'text': text,
            'hidden': [],
          },
          {},
          {},
        );
        await store.finishAnalysisOutput(output, 'JSON', '未读结局秘密', []);
        return (await store.analysisJob(id))!;
      }))!;
      await tester.pumpWidget(
        MaterialApp(
          home: AnalysisResultsPage(
            controller: controller,
            job: job,
            scopeChanges: scope,
            canDisplay: (_) async => allowed,
          ),
        ),
      );
      await waitForRealUi(
        tester,
        () => find.textContaining('内容已隐藏').evaluate().isNotEmpty,
      );
      expect(find.text('未读结局秘密'), findsNothing);
      allowed = true;
      scope.value++;
      await waitForRealUi(
        tester,
        () => find.text('未读结局秘密').evaluate().isNotEmpty,
      );
      allowed = false;
      scope.value++;
      await tester.pump();
      expect(find.text('未读结局秘密'), findsNothing);
      await waitForRealUi(
        tester,
        () => find.textContaining('内容已隐藏').evaluate().isNotEmpty,
      );
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    },
  );
}
