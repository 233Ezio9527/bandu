import 'dart:convert';

import 'package:bandu_reader/ai/work_coordinator.dart';
import 'package:bandu_reader/core/read_scope.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/reports/controller.dart';
import 'package:bandu_reader/ui/report_coverage_page.dart';
import 'package:bandu_reader/ui/reports_page.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'helpers/real_ui_wait.dart';
import 'helpers/report_access_fixture.dart';
import 'report_coverage_export_test.dart' show NoReportKeys;

Future<void> revealReport(WidgetTester tester, Finder target) async {
  if (target.evaluate().isEmpty) {
    await tester.scrollUntilVisible(
      target,
      150,
      scrollable: find
          .descendant(
            of: find.byType(ListView).last,
            matching: find.byType(Scrollable),
          )
          .first,
      maxScrolls: 60,
    );
  }
  await tester.ensureVisible(target);
  await tester.pump(const Duration(milliseconds: 300));
}

void main() {
  testWidgets(
    'report estimate is visible before paid start and calculates locally without a key or transport',
    (tester) async {
      final store = ReaderStore.forTest(NativeDatabase.memory()),
          vault = NoReportKeys();
      final seed = (await tester.runAsync(
        () => seedReportAccessFixture(store, parts: 5),
      ))!;
      final controller = ReportController(
        seed.repository,
        vault,
        coordinator: AiWorkCoordinator(),
        canUse: (_, _) async => true,
        requestFactory: () => throw StateError('No transport for estimate'),
      );
      final id = (await tester.runAsync(() => controller.prepare(seed.book)))!;
      try {
        await tester.pumpWidget(
          MaterialApp(
            home: ReportsPage(controller: controller, bookId: seed.book),
          ),
        );
        final button = find.byKey(ValueKey('report-estimate-refresh-$id'));
        await waitForRealUi(
          tester,
          () =>
              find.text('深度拆书报告').evaluate().isNotEmpty &&
              find.byType(CircularProgressIndicator).evaluate().isEmpty,
        );
        await revealReport(tester, button);
        await tester.tap(button);
        final estimate = find.byKey(ValueKey('report-estimate-$id'));
        await waitForRealUi(tester, () => estimate.evaluate().isNotEmpty);
        expect(tester.widget<Text>(estimate).data, contains('输入约'));
        expect(tester.widget<Text>(estimate).data, contains('输出约'));
        expect(find.textContaining('不是模型分词器或账单保证'), findsOneWidget);
        await tester.runAsync(
          () async => expect((await store.usageTotals()).attempts, 0),
        );
        expect(vault.reads, 0);
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 350));
        controller.dispose();
        await tester.runAsync(() => store.close());
      }
    },
  );
  testWidgets(
    'actual report page opens local missing-chapter list, pages it and never reveals unread title or starts AI',
    (tester) async {
      final store = ReaderStore.forTest(NativeDatabase.memory()),
          vault = NoReportKeys();
      final seed = (await tester.runAsync(
        () => seedReportAccessFixture(
          store,
          parts: 25,
          chapterTitles: [
            for (var i = 0; i < 25; i++) i == 24 ? '未读结局标题' : '待补章节$i',
          ],
        ),
      ))!;
      final part = seed.source.end ~/ 25, end = part * 24;
      await tester.runAsync(() async {
        await store.customStatement(
          "UPDATE analysis_outputs SET status='paused'",
        );
      });
      final controller = ReportController(
        seed.repository,
        vault,
        coordinator: AiWorkCoordinator(),
        canUse: (s, _) async => s.end <= end,
        allowedRanges: (_, _) async => [SourceRange(0, end)],
        requestFactory: () =>
            throw StateError('Local preview cannot request AI'),
      );
      try {
        await tester.pumpWidget(
          MaterialApp(
            home: ReportsPage(controller: controller, bookId: seed.book),
          ),
        );
        final open = find.byKey(const ValueKey('report-coverage-open'));
        await waitForRealUi(tester, () => open.evaluate().isNotEmpty);
        await revealReport(tester, open);
        await tester.tap(open);
        final summary = find.byKey(const ValueKey('report-coverage-summary'));
        await waitForRealUi(tester, () => summary.evaluate().isNotEmpty);
        expect(find.byType(ReportCoverageScreen), findsOneWidget);
        expect(tester.widget<Text>(summary).data, contains('还缺 $end'));
        expect(find.textContaining('未读结局标题'), findsNothing);
        final next = find.byKey(const ValueKey('report-coverage-next'));
        await revealReport(tester, next);
        await tester.tap(next);
        await waitForRealUi(
          tester,
          () => find
              .byKey(const ValueKey('report-coverage-chapter-20'))
              .evaluate()
              .isNotEmpty,
        );
        expect(find.textContaining('待补章节20'), findsOneWidget);
        expect(
          tester
              .widget<TextButton>(
                find.byKey(const ValueKey('report-coverage-next')),
              )
              .onPressed,
          isNull,
        );
        await tester.runAsync(() async {
          expect(await store.reports(seed.book), isEmpty);
          expect((await store.usageTotals()).attempts, 0);
        });
        expect(vault.reads, 0);
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 350));
        controller.dispose();
        await tester.runAsync(() => store.close());
      }
    },
  );

  testWidgets(
    'actual current/full export buttons write only safe sections unless explicit spoiler acknowledgement; current stays scoped after acknowledgement',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final store = ReaderStore.forTest(NativeDatabase.memory()),
          vault = NoReportKeys();
      final seed = (await tester.runAsync(
        () => seedReportAccessFixture(store, parts: 5),
      ))!;
      var limit = seed.source.end;
      final controller = ReportController(
        seed.repository,
        vault,
        coordinator: AiWorkCoordinator(),
        canUse: (s, _) async => s.end <= limit,
        requestFactory: () =>
            throw StateError('Existing report export cannot request AI'),
      );
      final id = (await tester.runAsync(() async {
        final id = await controller.prepare(seed.book);
        final nodes = await store
            .customSelect(
              'SELECT * FROM report_nodes WHERE report_id=$id ORDER BY level,ordinal',
            )
            .get();
        for (final node in nodes) {
          final text = node.read<int>('level') > 0
              ? 'ROOT HIDDEN'
              : node.read<int>('ordinal') == 0
              ? 'SAFE SECTION'
              : 'LATE HIDDEN';
          final json = jsonEncode({
            'brief': text,
            'sections': [
              {
                'heading': '依据',
                'body': text,
                'refs': [1],
                'inferred': true,
              },
            ],
          });
          await store.customStatement(
            "INSERT INTO report_versions(node_id,status,content,parsed_json,profile_json,created,updated) VALUES(?,'complete',?,?,'{}','','')",
            [node.read<int>('id'), json, json],
          );
          await store.customStatement(
            "UPDATE report_nodes SET status='complete' WHERE id=?",
            [node.read<int>('id')],
          );
        }
        await store.setReportStatus(id, 'complete');
        return id;
      }))!;
      limit = seed.source.end * 4 ~/ 5;
      final saved = <String>[];
      try {
        await tester.pumpWidget(
          MaterialApp(
            home: ReportResultsPage(
              controller: controller,
              reportId: id,
              saveFile: (file) async {
                saved.add(await file.readAsString());
                return true;
              },
            ),
          ),
        );
        final current = find.text('导出当前允许范围 Markdown');
        await waitForRealUi(tester, () => current.evaluate().isNotEmpty);
        Future<void> export(Finder button, int count) async {
          await revealReport(tester, button);
          // The saver records bytes before the export's async work-directory
          // cleanup finishes. Wait for the actual enabled control before the
          // next click; a disabled button is not an export attempt.
          await waitForRealUi(tester, () {
            final parent = find.ancestor(
              of: button,
              matching: find.byType(TextButton),
            );
            return parent.evaluate().isNotEmpty &&
                tester.widget<TextButton>(parent.first).onPressed != null;
          });
          await tester.tap(button);
          await waitForRealUi(
            tester,
            () => find
                .widgetWithText(FilledButton, '生成导出文件')
                .evaluate()
                .isNotEmpty,
          );
          await tester.tap(find.widgetWithText(FilledButton, '生成导出文件'));
          await waitForRealUi(tester, () => saved.length == count);
        }

        await export(current, 1);
        expect(saved.single, contains('SAFE SECTION'));
        expect(saved.single, isNot(contains('ROOT HIDDEN')));
        expect(find.text('导出完整报告 Markdown（含剧透）'), findsNothing);
        final acknowledge = find.text('查看完整报告（含剧透）');
        await revealReport(tester, acknowledge);
        await tester.tap(acknowledge);
        await waitForRealUi(
          tester,
          () => find
              .widgetWithText(FilledButton, '我已了解，查看报告')
              .evaluate()
              .isNotEmpty,
        );
        await tester.tap(find.widgetWithText(FilledButton, '我已了解，查看报告'));
        final full = find.text('导出完整报告 Markdown（含剧透）');
        await waitForRealUi(tester, () => full.evaluate().isNotEmpty);
        await export(full, 2);
        expect(saved[1], contains('ROOT HIDDEN'));
        expect(saved[1], contains('剧透'));
        await export(current, 3);
        expect(saved[2], contains('SAFE SECTION'));
        expect(saved[2], isNot(contains('ROOT HIDDEN')));
        await tester.runAsync(
          () async => expect((await store.usageTotals()).attempts, 0),
        );
        expect(vault.reads, 0);
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 350));
        controller.dispose();
        await tester.runAsync(() => store.close());
      }
    },
  );
}
