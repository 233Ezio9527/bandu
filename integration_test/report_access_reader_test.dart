import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/ai/chat_client.dart';
import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/work_coordinator.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/reports/controller.dart';
import 'package:bandu_reader/reports/export.dart';
import 'package:bandu_reader/ui/reports_page.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import '../test/ai_repository_test.dart' show MemoryVault;
import '../test/helpers/report_access_fixture.dart';
import '../test/helpers/reveal_control.dart';
import '../test/reading_workflow_test.dart' show settleDatabase;
import 'analysis_reader_test.dart' show screenshot, until;

class _ReportRequest extends ChatRequest {
  _ReportRequest(this.called);
  final VoidCallback called;
  @override
  Stream<ChatEvent> stream(
    ApiProfile profile,
    String key,
    List<Map<String, String>> messages, {
    Uri? testEndpoint,
  }) async* {
    called();
    yield ChatEvent(
      text: jsonEncode({
        'brief': '银狐在桥边等待，动机仍需验证。',
        'sections': [
          {
            'heading': '人物动机',
            'body': '现有资料还不足以确认银狐的用意。',
            'refs': [1],
            'inferred': true,
          },
        ],
      }),
      usage: 19,
      finish: 'stop',
    );
  }
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  WidgetController.hitTestWarningShouldBeFatal = true;
  testWidgets(
    'native scoped and explicitly acknowledged complete report access',
    (tester) async {
      const output = String.fromEnvironment('BANDU_TEST_OUTPUT');
      if (output.isEmpty) throw StateError('Owned diagnostic output required');
      final root = await Directory(output).createTemp('report-access-v036-'),
          capture = GlobalKey(),
          scope = ValueNotifier(0),
          store = ReaderStore(File('${root.path}/reader.sqlite'));
      ReportController? controller;
      var mockRequests = 0;
      try {
        final fixture = await seedReportAccessFixture(store, parts: 5);
        final original = File('${root.path}/originals/1.txt');
        await original.parent.create(recursive: true);
        await original.writeAsString(fixture.source.text);
        await store.customStatement('UPDATE books SET path=? WHERE id=?', [
          original.path,
          fixture.book,
        ]);
        var limit = fixture.source.end;
        final active = controller = ReportController(
          fixture.repository,
          MemoryVault()..values['p'] = 'offline-fixture-only',
          coordinator: AiWorkCoordinator(),
          canUse: (source, _) async =>
              source.bookId == fixture.book && source.end <= limit,
          requestFactory: () => _ReportRequest(() => mockRequests++),
        );
        await tester.pumpWidget(
          MaterialApp(
            builder: (_, child) => RepaintBoundary(key: capture, child: child!),
            home: ReportsPage(
              controller: active,
              bookId: fixture.book,
              scopeChanges: scope,
            ),
          ),
        );
        await settleDatabase(tester);
        tester.testTextInput.register();
        final prepare = find.text('准备报告（不请求 AI）');
        await revealControl(tester, prepare);
        await tester.tap(prepare);
        await until(
          tester,
          () async =>
              (await store.reports(fixture.book)).any((r) => r.prepared),
        );
        await settleDatabase(tester);
        final start = find.text('开始／手动继续');
        await revealControl(tester, start);
        await tester.tap(start);
        await until(
          tester,
          () async =>
              (await store.reports(fixture.book))
                  .any((r) => r.status == 'complete'),
        );
        await settleDatabase(tester);
        final report = (await store.reports(fixture.book)).single;
        final nodes = await store
            .customSelect(
              'SELECT id,level,ordinal FROM report_nodes WHERE report_id=${report.id} ORDER BY level,ordinal',
            )
            .get();
        final first = nodes.first.read<int>('id'),
            ids = nodes.map((r) => r.read<int>('id')).toList();
        limit = fixture.source.end * 4 ~/ 5;
        final view = find.text('查看报告与导出');
        await revealControl(tester, view);
        await tester.tap(view);
        await settleDatabase(tester);
        await revealControl(tester, find.textContaining('分节 #$first · 第 1 层'));
        for (final id in ids.skip(1)) {
          expect(find.textContaining('分节 #$id · 第'), findsNothing);
        }
        await screenshot(capture, '${root.path}/scoped-report.png');
        final complete = find.text('查看完整报告（含剧透）');
        await revealControl(tester, complete, delta: -100);
        await tester.tap(complete);
        await tester.pumpAndSettle();
        await tester.tap(find.widgetWithText(FilledButton, '我已了解，查看报告'));
        await settleDatabase(tester);
        await revealControl(
          tester,
          find.textContaining('已临时允许本报告剧透'),
          delta: -100,
        );
        await screenshot(capture, '${root.path}/complete-report.png');
        expect(
          await active.readableNodes(report, ids, spoilersAcknowledged: true),
          ids.toSet(),
        );
        final snapshot = await snapshotReport(
          active,
          report,
          Directory('${root.path}/export'),
          details: true,
          spoilersAcknowledged: true,
        );
        final markdown = await ReportExportJob().run(
          snapshot,
          File('${root.path}/complete-report.md'),
          pdf: false,
        );
        final pdf = await ReportExportJob().run(
          snapshot,
          File('${root.path}/complete-report.pdf'),
          pdf: true,
        );
        expect(await markdown.readAsString(), contains('可能包含当前阅读范围外'));
        scope.value++;
        await settleDatabase(tester);
        expect(find.textContaining('已临时允许本报告剧透'), findsNothing);
        await revealControl(tester, find.textContaining('分节 #$first · 第 1 层'));
        await screenshot(capture, '${root.path}/revoked-report.png');
        await tester.pageBack();
        await settleDatabase(tester);
        await revealControl(tester, view);
        await tester.tap(view);
        await settleDatabase(tester);
        expect(find.textContaining('已临时允许本报告剧透'), findsNothing);
        expect(
          await store.readRanges(fixture.book, 0, fixture.source.end),
          isEmpty,
        );
        expect((await fixture.repository.settings(fixture.book)).strict, true);
        expect(mockRequests, 3);
        expect((await store.usageTotals()).attempts, 3);
        expect(
          await active.readableNodes(report, ids, spoilersAcknowledged: false),
          {first},
        );
        final files = <String, String>{};
        for (final file in [original, markdown, pdf, snapshot]) {
          files[file.uri.pathSegments.last] =
              (await sha256.bind(file.openRead()).first).toString();
        }
        await File('${root.path}/result.json').writeAsString(
          jsonEncode({
            'version': '0.36.0',
            'schema': 21,
            'syntheticOnly': true,
            'realApiRequests': 0,
            'mockRequests': mockRequests,
            'book': fixture.book,
            'report': report.id,
            'nodes': ids,
            'allowedNode': first,
            'units': fixture.source.end,
            'readLimit': limit,
            'sourceSha256Utf8': sha256
                .convert(utf8.encode(fixture.source.text))
                .toString(),
            'strictUnchanged': true,
            'readRangesUnchanged': true,
            'ackRevokedOnScopeChange': true,
            'reopenRequiresAcknowledgement': true,
            'files': files,
          }),
        );
        expect(tester.takeException(), isNull);
      } catch (error, stack) {
        if (capture.currentContext != null) {
          await screenshot(capture, '${root.path}/error.png');
        }
        await File('${root.path}/error.txt').writeAsString('$error\n$stack');
        rethrow;
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
        controller?.dispose();
        scope.dispose();
        await store.close();
      }
    },
  );
}
