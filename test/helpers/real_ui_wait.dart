import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

/// SQLite/isolate/file responses use real time, while route animations and
/// debounces use the widget test clock. Await the actual UI state, never merely
/// the absence of a spinner (a chained query may not have pushed its route yet).
Future<void> waitForRealUi(
  WidgetTester tester,
  bool Function() ready, {
  String reason = 'Expected UI state was not reached',
  Duration timeout = const Duration(seconds: 15),
}) async {
  final watch = Stopwatch()..start();
  while (watch.elapsed < timeout) {
    await tester.pump(const Duration(milliseconds: 50));
    if (ready()) return;
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 30)),
    );
  }
  final labels = <String>[
    for (final widget in tester.allWidgets)
      if (widget is Text && widget.data != null)
        widget.data!
      else if (widget is SelectableText && widget.data != null)
        widget.data!,
  ].take(40).map((text) => text.length > 200 ? text.substring(0, 200) : text);
  fail('$reason after ${watch.elapsed}. Visible labels: ${labels.join(' | ')}');
}
