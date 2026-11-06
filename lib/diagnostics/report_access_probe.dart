// Owned synthetic-library diagnostics only; normal entry never imports this.
import 'disposal_wait.dart';

import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';

import '../ai/key_vault.dart';
import '../ai/repository.dart';
import '../ai/work_coordinator.dart';
import '../data/reader_store.dart';
import '../reports/controller.dart';
import '../ui/continuous_reader.dart';
import '../ui/reports_page.dart';

class _NoCredentials implements KeyVault {
  @override
  Future<String?> read(String id) async =>
      throw StateError('No credentials in report-access probe');
  @override
  Future<void> write(String id, String value) async =>
      throw StateError('No credential writes');
  @override
  Future<void> delete(String id) async =>
      throw StateError('No credential deletes');
}

Future<void> runReportAccessProbe({
  required ReaderStore store,
  required Directory root,
  required Future<Element> Function(bool Function(Widget)) wait,
  required Future<void> Function(Duration) frames,
  required Future<void> Function(String) sample,
}) async {
  final plan = jsonDecode(
    await File('${root.path}/report-memory.json').readAsString(),
  ) as Map;
  final reportId = plan['reportId'] as int, repository = AiRepository(store);
  final settings = await repository.settings(1);
  if (!settings.strict || plan['synthetic'] != true) {
    throw StateError('Owned strict synthetic report required');
  }
  Future<String> ranges() async => jsonEncode([
    for (final row
        in await store
            .customSelect(
              'SELECT start,end FROM read_ranges WHERE book_id=1 ORDER BY start',
            )
            .get())
      [row.read<int>('start'), row.read<int>('end')],
  ]);
  final beforeRanges = await ranges(),
      beforeSettings = jsonEncode(settings.toJson()),
      beforeUsage = await store.usageTotals();
  final controller = ReportController(
    repository,
    _NoCredentials(),
    coordinator: AiWorkCoordinator(),
    canUse: (_, _) async => false,
    requestFactory: () => throw StateError('No AI in report-access probe'),
  );
  final scope = ValueNotifier(0);
  var confirmations = 0, pagesAfterClose = 0;
  try {
    for (var cycle = 0; cycle < 4; cycle++) {
      final reader = await wait((w) => w is ContinuousReader),
          navigator = Navigator.of(reader);
      final closed = navigator.push<void>(
        MaterialPageRoute(
          builder: (_) => ReportResultsPage(
            controller: controller,
            reportId: reportId,
            scopeChanges: scope,
          ),
        ),
      );
      final page = await wait((w) => w is ReportResultsPage);
      final show = await wait(
        (w) =>
            w is TextButton &&
            w.child is Text &&
            (w.child as Text).data == '查看完整报告（含剧透）',
      );
      await frames(const Duration(milliseconds: 350));
      await sample('report-scoped-$cycle');
      (show.widget as TextButton).onPressed!();
      final approve = await wait(
        (w) =>
            w is FilledButton &&
            w.child is Text &&
            (w.child as Text).data == '我已了解，查看报告',
      );
      (approve.widget as FilledButton).onPressed!();
      await wait(
        (w) => w is Text && (w.data?.startsWith('已临时允许本报告剧透') ?? false),
      );
      confirmations++;
      await frames(const Duration(milliseconds: 350));
      await sample('report-complete-$cycle');
      scope.value++;
      await wait(
        (w) =>
            w is TextButton &&
            w.child is Text &&
            (w.child as Text).data == '查看完整报告（含剧透）',
      );
      await frames(const Duration(milliseconds: 350));
      await sample('report-revoked-$cycle');
      Navigator.of(page).pop();
      await closed;
      await frames(const Duration(milliseconds: 450));
      await wait((w) => w is ContinuousReader);
      void count(Element element) {
        if (element.widget is ReportResultsPage) pagesAfterClose++;
        element.visitChildren(count);
      }

      await waitForDiagnosticDisposal(
        root: navigator.context as Element,
        matches: (w) => w is ReportResultsPage,
        frames: frames,
      );
      count(navigator.context as Element);
      if (pagesAfterClose != 0) {
        throw StateError('Report result pages remain mounted');
      }
      await sample('report-closed-$cycle');
    }
    final afterUsage = await store.usageTotals();
    if (await ranges() != beforeRanges ||
        jsonEncode((await repository.settings(1)).toJson()) != beforeSettings ||
        afterUsage.attempts != beforeUsage.attempts ||
        afterUsage.reportedTokens != beforeUsage.reportedTokens) {
      throw StateError(
        'Report-access probe changed read scope, settings or usage',
      );
    }
    await File('${root.path}/report-access-probe.json').writeAsString(
      jsonEncode({
        'synthetic': true,
        'realApiRequests': 0,
        'cycles': 4,
        'confirmations': confirmations,
        'reportId': reportId,
        'readRangesPreserved': true,
        'settingsPreserved': true,
        'ledgerPreserved': true,
        'reopenedBlocked': true,
        'scopeChangeRevoked': true,
        'mountedPagesAfterClose': pagesAfterClose,
        'forcedGc': false,
      }),
    );
  } finally {
    controller.dispose();
    scope.dispose();
  }
}
