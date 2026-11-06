import 'dart:convert';

import 'package:bandu_reader/ai/chat_client.dart';
import 'package:bandu_reader/ai/key_vault.dart';
import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/session.dart';
import 'package:bandu_reader/ai/work_coordinator.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/reports/controller.dart';
import 'package:bandu_reader/ui/book_chat.dart';
import 'package:bandu_reader/ui/explanation_view.dart';
import 'package:bandu_reader/ui/reports_page.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'helpers/real_ui_wait.dart';
import 'helpers/report_access_fixture.dart';

class _Vault implements KeyVault {
  @override
  Future<String?> read(String id) async => 'offline-only';
  @override
  Future<void> write(String id, String value) async {}
  @override
  Future<void> delete(String id) async {}
}

class _Mock extends ChatRequest {
  @override
  Stream<ChatEvent> stream(
    ApiProfile p,
    String key,
    List<Map<String, String>> messages, {
    Uri? testEndpoint,
  }) async* {
    final report = messages.last['content']!.contains('输入资料');
    yield ChatEvent(
      text: report
          ? jsonEncode({
              'brief': '银狐在桥边等候，动机还需验证。',
              'sections': [
                {
                  'heading': '人物动机',
                  'body': '银狐为何等待仍需更多原文支持。',
                  'refs': [1],
                  'inferred': true,
                },
              ],
            })
          : '**银狐**仍在桥边。',
      usage: 19,
      finish: 'stop',
    );
  }
}

Future<void> _reveal(WidgetTester tester, Finder finder) async {
  await tester.scrollUntilVisible(
    finder,
    150,
    scrollable: find
        .descendant(
          of: find.byType(ListView).last,
          matching: find.byType(Scrollable),
        )
        .first,
    maxScrolls: 50,
  );
  await tester.pumpAndSettle();
  await tester.ensureVisible(finder);
  await tester.pumpAndSettle();
  expect(finder.hitTestable(), findsOneWidget);
}

void main() {
  testWidgets(
    'an entirely hidden report page still permits reaching later safe sections',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final store = ReaderStore.forTest(NativeDatabase.memory());
      final fixture = (await tester.runAsync(
        () => seedReportAccessFixture(store, parts: 81),
      ))!;
      var limitedScope = false;
      final controller = ReportController(
        fixture.repository,
        _Vault(),
        coordinator: AiWorkCoordinator(),
        requestFactory: _Mock.new,
        canUse: (source, _) async =>
            !limitedScope ||
            (source.start >= fixture.source.end * 60 ~/ 81 &&
                source.end <= fixture.source.end * 64 ~/ 81),
      );
      final reportId = (await tester.runAsync(() async {
        final id = await controller.prepare(fixture.book);
        await controller.start(id);
        return id;
      }))!;
      final safe = (await tester.runAsync(
        () => store
            .customSelect(
              'SELECT id FROM report_nodes WHERE report_id=$reportId AND level=0 AND ordinal=15',
            )
            .getSingle(),
      ))!.read<int>('id');
      limitedScope = true;
      try {
        await tester.pumpWidget(
          MaterialApp(
            home: ReportResultsPage(controller: controller, reportId: reportId),
          ),
        );
        await waitForRealUi(
          tester,
          () => find.text('查看完整报告（含剧透）').evaluate().isNotEmpty,
        );
        final next = find.widgetWithText(TextButton, '下一页');
        await _reveal(tester, next);
        expect(tester.widget<TextButton>(next).onPressed, isNotNull);
        expect(find.textContaining('分节 #'), findsNothing);
        await tester.tap(next);
        await waitForRealUi(
          tester,
          () => find.textContaining('分节 #$safe · 第 1 层').evaluate().isNotEmpty,
        );
        await _reveal(tester, find.textContaining('分节 #$safe · 第 1 层'));
        final previous = find.widgetWithText(TextButton, '上一页');
        await _reveal(tester, previous);
        await tester.tap(previous);
        await waitForRealUi(
          tester,
          () => find.text('查看完整报告（含剧透）').evaluate().isNotEmpty,
        );
        expect(find.textContaining('分节 #$safe · 第 1 层'), findsNothing);
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
        controller.dispose();
        await tester.runAsync(store.close);
      }
    },
  );
  testWidgets(
    'default report retains safe sections while hiding their unread siblings and ancestors',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final store = ReaderStore.forTest(NativeDatabase.memory());
      final fixture = (await tester.runAsync(
        () => seedReportAccessFixture(store, parts: 5),
      ))!;
      var limit = fixture.source.end;
      final controller = ReportController(
        fixture.repository,
        _Vault(),
        coordinator: AiWorkCoordinator(),
        requestFactory: _Mock.new,
        canUse: (source, _) async => source.end <= limit,
      );
      final reportId = (await tester.runAsync(() async {
        final id = await controller.prepare(fixture.book);
        await controller.start(id);
        return id;
      }))!;
      limit = fixture.source.end * 4 ~/ 5;
      final nodes = (await tester.runAsync(
        () => store
            .customSelect(
              'SELECT id,level,ordinal FROM report_nodes WHERE report_id=$reportId ORDER BY level,ordinal',
            )
            .get(),
      ))!;
      try {
        await tester.pumpWidget(
          MaterialApp(
            home: ReportResultsPage(controller: controller, reportId: reportId),
          ),
        );
        await waitForRealUi(
          tester,
          () => find.text('查看完整报告（含剧透）').evaluate().isNotEmpty,
        );
        final first = nodes.first.read<int>('id');
        await _reveal(tester, find.textContaining('分节 #$first · 第 1 层'));
        for (final node in nodes.skip(1)) {
          expect(
            find.textContaining('分节 #${node.read<int>('id')} · 第'),
            findsNothing,
          );
        }
        expect((await tester.runAsync(() => store.usageTotals()))!.attempts, 3);
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
        controller.dispose();
        await tester.runAsync(store.close);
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
      'complete report requires temporary spoiler acknowledgement at $size',
      (tester) async {
        await tester.binding.setSurfaceSize(size);
        addTearDown(() => tester.binding.setSurfaceSize(null));
        final store = ReaderStore.forTest(NativeDatabase.memory()),
            scope = ValueNotifier(0);
        final fixture = (await tester.runAsync(
          () => seedReportAccessFixture(store),
        ))!;
        var allowed = true;
        final controller = ReportController(
          fixture.repository,
          _Vault(),
          coordinator: AiWorkCoordinator(),
          requestFactory: _Mock.new,
          canUse: (_, _) async => allowed,
        );
        final id = (await tester.runAsync(() async {
          final id = await controller.prepare(fixture.book);
          await controller.start(id);
          return id;
        }))!;
        allowed = false;
        Future<void> open() async {
          await tester.pumpWidget(
            MaterialApp(
              theme: ThemeData(platform: TargetPlatform.android),
              home: ReportResultsPage(
                controller: controller,
                reportId: id,
                scopeChanges: scope,
              ),
            ),
          );
          await waitForRealUi(
            tester,
            () => find.text('查看完整报告（含剧透）').evaluate().isNotEmpty,
          );
        }

        try {
          await open();
          expect(find.text('银狐为何等待仍需更多原文支持。'), findsNothing);
          await _reveal(tester, find.text('查看完整报告（含剧透）'));
          await tester.tap(find.text('查看完整报告（含剧透）'));
          await tester.pumpAndSettle();
          await tester.tap(find.widgetWithText(TextButton, '取消'));
          await tester.pumpAndSettle();
          expect(find.text('银狐为何等待仍需更多原文支持。'), findsNothing);
          await tester.tap(find.text('查看完整报告（含剧透）'));
          await tester.pumpAndSettle();
          final confirm = find.widgetWithText(FilledButton, '我已了解，查看报告');
          await tester.ensureVisible(confirm);
          await tester.tap(confirm);
          await waitForRealUi(
            tester,
            () => find.text('导出当前允许范围 Markdown').evaluate().isNotEmpty,
          );
          expect(find.textContaining('已临时允许本报告剧透'), findsOneWidget);
          expect(
            (await tester.runAsync(
              () => fixture.repository.settings(fixture.book),
            ))!.strict,
            true,
          );
          expect(
            (await tester.runAsync(
              () => store.readRanges(fixture.book, 0, fixture.source.end),
            ))!,
            isEmpty,
          );
          expect(
            (await tester.runAsync(() => store.usageTotals()))!.attempts,
            1,
          );
          await _reveal(tester, find.text('银狐为何等待仍需更多原文支持。'));
          scope.value++;
          await tester.pump();
          expect(find.text('银狐为何等待仍需更多原文支持。'), findsNothing);
          await waitForRealUi(
            tester,
            () => find.text('查看完整报告（含剧透）').evaluate().isNotEmpty,
          );
          await _reveal(tester, find.text('查看完整报告（含剧透）'));
          await tester.tap(find.text('查看完整报告（含剧透）'));
          await tester.pumpAndSettle();
          await tester.tap(find.widgetWithText(FilledButton, '我已了解，查看报告'));
          await waitForRealUi(
            tester,
            () => find.textContaining('已临时允许本报告剧透').evaluate().isNotEmpty,
          );
          tester.binding.handleAppLifecycleStateChanged(
            AppLifecycleState.paused,
          );
          await tester.pump();
          tester.binding.handleAppLifecycleStateChanged(
            AppLifecycleState.resumed,
          );
          await tester.pump();
          expect(find.textContaining('已临时允许本报告剧透'), findsNothing);
          await waitForRealUi(
            tester,
            () => find.text('查看完整报告（含剧透）').evaluate().isNotEmpty,
          );
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pumpAndSettle();
          await open();
          expect(find.textContaining('已临时允许本报告剧透'), findsNothing);
          expect(tester.takeException(), isNull);
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pumpAndSettle();
          controller.dispose();
          scope.dispose();
          await tester.runAsync(store.close);
        }
      },
    );
    testWidgets(
      'report preparation, generation, source folding and history fit $size',
      (tester) async {
        await tester.binding.setSurfaceSize(size);
        addTearDown(() => tester.binding.setSurfaceSize(null));
        final store = ReaderStore.forTest(NativeDatabase.memory()),
            scope = ValueNotifier(0);
        final fixture = (await tester.runAsync(
          () => seedReportAccessFixture(store),
        ))!;
        var allowed = true;
        final controller = ReportController(
          fixture.repository,
          _Vault(),
          coordinator: AiWorkCoordinator(),
          requestFactory: _Mock.new,
          canUse: (_, _) async => allowed,
        );
        addTearDown(() async {
          controller.pause(immediately: true);
          await tester.pump(const Duration(milliseconds: 1));
          await tester.runAsync(
            () => controller.waitForIdle().timeout(const Duration(seconds: 3)),
          );
          controller.dispose();
          scope.dispose();
          await tester.runAsync(store.close);
        });
        await tester.pumpWidget(
          MaterialApp(
            theme: ThemeData(platform: TargetPlatform.android),
            builder: (context, child) => MediaQuery(
              data: MediaQuery.of(context)
                  .copyWith(viewInsets: const EdgeInsets.only(bottom: 160)),
              child: child!,
            ),
            home: ReportsPage(
              controller: controller,
              bookId: fixture.book,
              scopeChanges: scope,
            ),
          ),
        );
        await waitForRealUi(
          tester,
          () => find.byType(ListView).evaluate().isNotEmpty,
        );
        final prepare = find.widgetWithText(FilledButton, '准备报告（不请求 AI）');
        await _reveal(tester, prepare);
        await tester.tap(prepare);
        await waitForRealUi(
          tester,
          () => find.textContaining('报告 #1 · 已暂停').evaluate().isNotEmpty,
        );
        expect((await tester.runAsync(() => store.usageTotals()))!.attempts, 0);
        final start = find.widgetWithText(FilledButton, '开始／手动继续');
        await _reveal(tester, start);
        await tester.tap(start);
        await waitForRealUi(
          tester,
          () => find.textContaining('报告 #1 · 已完成').evaluate().isNotEmpty,
        );
        final results = find.widgetWithText(TextButton, '查看报告与导出');
        await _reveal(tester, results);
        await tester.tap(results);
        await waitForRealUi(
          tester,
          () => find.text('导出当前允许范围 PDF').evaluate().isNotEmpty,
        );
        expect(find.text('人物动机（分析／推测）'), findsOneWidget);
        allowed = false;
        scope.value++;
        await tester.pump();
        expect(find.text('人物动机（分析／推测）'), findsNothing);
        await waitForRealUi(
          tester,
          () => find.textContaining('报告资料不在当前允许范围').evaluate().isNotEmpty,
        );
        allowed = true;
        scope.value++;
        await waitForRealUi(
          tester,
          () => find.text('导出当前允许范围 PDF').evaluate().isNotEmpty,
        );
        expect((await tester.runAsync(() => store.usageTotals()))!.attempts, 1);
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
      },
    );
    testWidgets(
      'whole-book chat streams a separate topic with keyboard at $size',
      (tester) async {
        await tester.binding.setSurfaceSize(size);
        addTearDown(() => tester.binding.setSurfaceSize(null));
        final store = ReaderStore.forTest(NativeDatabase.memory()),
            fixture = (await tester.runAsync(
              () => seedReportAccessFixture(store),
            ))!;
        final session = CompanionSession(
          fixture.repository,
          _Vault(),
          scopeCheck: (_, _) async => true,
          requestFactory: _Mock.new,
        );
        addTearDown(() async {
          session.dispose();
          await tester.runAsync(store.close);
        });
        await tester.pumpWidget(
          MaterialApp(
            theme: ThemeData(platform: TargetPlatform.android),
            builder: (context, child) => MediaQuery(
              data: MediaQuery.of(context)
                  .copyWith(viewInsets: const EdgeInsets.only(bottom: 160)),
              child: child!,
            ),
            home: BookChatPage(
              bookId: fixture.book,
              repository: fixture.repository,
              session: session,
              source: () async => fixture.source,
              canDisplay: (_) async => true,
              onDiscuss: (_) async {},
            ),
          ),
        );
        await _reveal(tester, find.byType(TextField));
        await tester.enterText(find.byType(TextField), '银狐为什么等候？');
        final send = find.widgetWithText(FilledButton, '开始新话题');
        await _reveal(tester, send);
        await tester.tap(send);
        await waitForRealUi(
          tester,
          () => session.current?.status == 'complete',
        );
        expect(session.current!.wholeBookChat, true);
        expect(session.current!.question, '银狐为什么等候？');
        expect(find.byType(ExplanationView), findsOneWidget);
        expect(
          (await tester.runAsync(
            () => fixture.repository.history(fixture.book, wholeBookChat: true),
          ))!,
          hasLength(1),
        );
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
      },
    );
  }
}
