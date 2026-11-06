// Diagnostic-only transition synchronization; never forces garbage collection.
import 'package:flutter/widgets.dart';

Future<void> waitForDiagnosticDisposal({
  required Element root,
  required bool Function(Widget) matches,
  required Future<void> Function(Duration) frames,
  bool Function()? extraSettled,
}) async {
  final watch = Stopwatch()..start();
  while (true) {
    var remaining = 0;
    void visit(Element element) {
      if (matches(element.widget)) remaining++;
      element.visitChildren(visit);
    }

    visit(root);
    if (remaining == 0 && (extraSettled?.call() ?? true)) return;
    if (watch.elapsed >= const Duration(seconds: 5)) {
      throw StateError(
        'Diagnostic route or cache did not dispose within 5 seconds',
      );
    }
    await frames(const Duration(milliseconds: 50));
  }
}
