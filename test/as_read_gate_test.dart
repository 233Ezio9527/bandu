import 'package:bandu_reader/core/as_read_gate.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets(
    'read dwell does not send; candidate waits until ten seconds after movement',
    (tester) async {
      var sends = 0;
      final gate = AsReadGate(() => sends++);
      addTearDown(gate.dispose);
      gate.update(active: true, idle: true, candidate: false);
      await tester.pump(const Duration(seconds: 2));
      gate.update(active: true, idle: true, candidate: true);
      await tester.pump(const Duration(seconds: 7));
      expect(sends, 0);
      await tester.pump(const Duration(seconds: 1));
      expect(sends, 1);
      gate.update(active: true, idle: true, candidate: true);
      await tester.pump(const Duration(seconds: 30));
      expect(sends, 1);
    },
  );

  testWidgets(
    'scrolling resets the entire idle wait even with a complete chapter',
    (tester) async {
      var sends = 0;
      final gate = AsReadGate(() => sends++);
      addTearDown(gate.dispose);
      gate.update(active: true, idle: true, candidate: true);
      await tester.pump(const Duration(seconds: 9));
      gate.update(active: true, idle: false, candidate: true);
      await tester.pump(const Duration(seconds: 5));
      expect(sends, 0);
      gate.update(active: true, idle: true, candidate: true);
      await tester.pump(const Duration(seconds: 9));
      expect(sends, 0);
      await tester.pump(const Duration(seconds: 1));
      expect(sends, 1);
    },
  );

  testWidgets('background, manual pause and disposal cannot wake a paid task', (
    tester,
  ) async {
    var sends = 0;
    final gate = AsReadGate(() => sends++);
    gate.update(active: true, idle: true, candidate: true);
    await tester.pump(const Duration(seconds: 9));
    gate.update(active: false, idle: true, candidate: true);
    await tester.pump(const Duration(seconds: 30));
    gate.update(active: false, idle: true, candidate: true);
    expect(sends, 0);
    gate.update(active: true, idle: true, candidate: true);
    await tester.pump(const Duration(seconds: 5));
    gate.dispose();
    await tester.pump(const Duration(seconds: 30));
    gate.update(active: true, idle: true, candidate: true);
    expect(sends, 0);
  });

  testWidgets(
    'late local evidence can qualify after idle, without a second wait',
    (tester) async {
      var sends = 0;
      final gate = AsReadGate(() => sends++);
      addTearDown(gate.dispose);
      gate.update(active: true, idle: true, candidate: false);
      await tester.pump(const Duration(seconds: 12));
      expect(sends, 0);
      gate.update(active: true, idle: true, candidate: true);
      expect(sends, 1);
      gate.update(active: false, idle: true, candidate: true);
      await tester.pump(const Duration(seconds: 30));
      expect(sends, 1);
    },
  );
}
