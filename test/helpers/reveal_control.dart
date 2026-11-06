import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

/// A lazy child can exist before its post-layout scroll position has settled.
/// Reveal the whole interactive control, including with a simulated keyboard.
Future<void> revealControl(
  WidgetTester tester,
  Finder control, {
  double delta = 100,
}) async {
  await tester.scrollUntilVisible(
    control,
    delta,
    scrollable: find.byType(Scrollable).first,
  );
  await tester.pumpAndSettle();
  await Scrollable.ensureVisible(tester.element(control), alignment: .5);
  await tester.pumpAndSettle();
  expect(control.hitTestable(), findsOneWidget);
}
