// Generated-library diagnostics only; normal entry never imports this file.
import 'disposal_wait.dart';

import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';

import '../ai/pricing.dart';
import '../data/reader_store.dart';
import '../ui/ai_usage_page.dart';
import '../ui/continuous_reader.dart';

Future<void> runUsageCostProbe({
  required ReaderStore store,
  required Directory root,
  required Future<Element> Function(bool Function(Widget)) wait,
  required Future<void> Function(Duration) frames,
  required Future<void> Function(String) sample,
}) async {
  const pricing = ApiPricing(
    model: 'synthetic',
    currency: 'CNY',
    inputMicroPerMillion: 2000000,
    outputMicroPerMillion: 3000000,
  );
  final before = await store.usageTotals();
  if (before.attempts != 10000 || before.reportedAttempts != 9000) {
    throw StateError('Expected the unchanged synthetic usage ledger');
  }
  await store.customStatement(
    '''UPDATE ai_usage_attempts SET reported_input=300,
    reported_output=100,reported_cached_input=60,pricing_json=?
    WHERE profile_id='memory' AND reported_total=400''',
    [jsonEncode(pricing.toJson())],
  );
  final prepared = await store.usageCosts();
  if (prepared.pricedAttempts != 9000 ||
      prepared.currencies.single.amount.display != '8.100000 CNY') {
    throw StateError('Large synthetic cost aggregation differs');
  }
  for (var cycle = 0; cycle < 4; cycle++) {
    final reader = await wait((w) => w is ContinuousReader);
    final navigator = Navigator.of(reader);
    final closed = navigator.push<void>(
      MaterialPageRoute(builder: (_) => AiUsagePage(store: store, bookId: 1)),
    );
    final page = await wait((w) => w is AiUsagePage);
    await wait((w) => w is Text && w.data == '按保存单价估算 8.100000 CNY · 9000 次尝试');
    await frames(const Duration(milliseconds: 350));
    await sample('usage-cost-open-$cycle');
    Navigator.of(page).pop();
    await closed;
    await frames(const Duration(milliseconds: 450));
    await wait((w) => w is ContinuousReader);
    var remaining = 0;
    void visit(Element element) {
      if (element.widget is AiUsagePage) remaining++;
      element.visitChildren(visit);
    }

    await waitForDiagnosticDisposal(
      root: navigator.context as Element,
      matches: (w) => w is AiUsagePage,
      frames: frames,
    );
    visit(navigator.context as Element);
    if (remaining != 0) throw StateError('Cost pages remain mounted');
    await sample('usage-cost-closed-$cycle');
  }
  await store.customStatement(
    '''UPDATE ai_usage_attempts SET reported_input=NULL,
    reported_output=NULL,reported_cached_input=NULL,pricing_json=NULL
    WHERE profile_id='memory' ''',
  );
  final after = await store.usageTotals();
  if (after.attempts != before.attempts ||
      after.reportedTokens != before.reportedTokens ||
      after.reportedAttempts != before.reportedAttempts ||
      (await store.usageCosts()).pricedAttempts != 0) {
    throw StateError('Cost probe changed the original synthetic usage totals');
  }
  await File('${root.path}/usage-cost-probe.json').writeAsString(
    jsonEncode({
      'synthetic': true,
      'realApiRequests': 0,
      'seededAttempts': 10000,
      'pricedAttempts': 9000,
      'missingSplitAttempts': 1000,
      'expectedCost': '8.100000 CNY',
      'cycles': 4,
      'mountedPagesAfterClose': 0,
      'originalLedgerTotalsPreserved': true,
      'temporaryPricingFieldsRestored': true,
      'costQueryBatchLimit': 128,
      'uiPageLimit': 30,
    }),
  );
}
