import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'real_ui_wait.dart';

bool importReviewReady(WidgetTester tester) => find
    .byKey(const ValueKey('import-review-confirm'))
    .evaluate()
    .any((element) => (element.widget as FilledButton).onPressed != null);

Future<void> waitForImportReview(WidgetTester tester, {String? name}) =>
    waitForRealUi(
      tester,
      () =>
          importReviewReady(tester) &&
          (name == null || find.text(name).evaluate().isNotEmpty),
      reason: 'The actual precommit import preview must be ready',
    );

Future<void> confirmImportReview(WidgetTester tester) async {
  await waitForImportReview(tester);
  await tester.pump(const Duration(milliseconds: 350));
  await tester.tap(find.byKey(const ValueKey('import-review-confirm')));
}

Future<void> confirmImportBatch(WidgetTester tester) async {
  await waitForRealUi(
    tester,
    () => find
        .byKey(const ValueKey('import-batch-confirm'))
        .evaluate()
        .isNotEmpty,
  );
  await tester.pump(const Duration(milliseconds: 350));
  await tester.tap(find.byKey(const ValueKey('import-batch-confirm')));
}
