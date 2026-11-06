import 'package:bandu_reader/ai/key_vault.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/ai/work_coordinator.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/reports/controller.dart';
import 'package:bandu_reader/reports/directions.dart';
import 'package:bandu_reader/ui/reports_page.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'helpers/reveal_control.dart';
import 'reading_workflow_test.dart' show settleDatabase, closeTestStore;

class _NoKeys implements KeyVault {
  @override
  Future<String?> read(String id) async =>
      throw StateError('No key reads allowed');
  @override
  Future<void> write(String id, String value) async =>
      throw StateError('No key writes allowed');
  @override
  Future<void> delete(String id) async =>
      throw StateError('No key changes allowed');
}

class _Capture extends ReportController {
  _Capture(ReaderStore store)
    : super(
        AiRepository(store),
        _NoKeys(),
        coordinator: AiWorkCoordinator(),
        canUse: (_, _) async => false,
      );
  String? preparedFocus;
  @override
  Future<int> prepare(
    int bookId, {
    String focus = '情节、人物与关系',
    int tokenLimit = 0,
  }) async {
    preparedFocus = focus;
    return 1;
  }
}

void main() {
  WidgetController.hitTestWarningShouldBeFatal = true;
  for (final size in [
    const Size(393, 852),
    const Size(852, 393),
    const Size(800, 1280),
    const Size(1280, 800),
  ]) {
    testWidgets(
      'multiple report directions preserve supplemental text at $size',
      (tester) async {
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1;
        addTearDown(() {
          tester.view.resetViewInsets();
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });
        final active = ReaderStore.forTest(NativeDatabase.memory());
        final controller = _Capture(active);
        try {
          final book = (await tester.runAsync(
            () => active.addBook('方向样本', '/synthetic.txt'),
          ))!;
          await tester.pumpWidget(
            MaterialApp(
              home: ReportsPage(controller: controller, bookId: book),
            ),
          );
          await settleDatabase(tester);
          final first = find.widgetWithText(FilterChip, reportDirections.first),
              second = find.widgetWithText(FilterChip, reportDirections[1]);
          expect(tester.widget<FilterChip>(first).selected, true);
          await revealControl(tester, second);
          await tester.tap(second);
          await tester.pumpAndSettle();
          final input = find.byType(TextField).first;
          await revealControl(tester, input);
          await tester.enterText(input, '希望重点了解动物种族的生态');
          tester.view.viewInsets = FakeViewPadding(
            bottom: size.height < 500 ? 100 : 240,
          );
          await tester.pumpAndSettle();
          await revealControl(tester, first, delta: -100);
          await tester.tap(first);
          await tester.pumpAndSettle();
          expect(
            tester.widget<TextField>(input).controller!.text,
            '希望重点了解动物种族的生态',
          );
          tester.view.resetViewInsets();
          tester.testTextInput.hide();
          await tester.pumpAndSettle();
          final prepare = find.text('准备报告（不请求 AI）');
          await revealControl(tester, prepare);
          await tester.tap(prepare);
          await settleDatabase(tester);
          expect(controller.preparedFocus, '世界观、设定与动物种族；希望重点了解动物种族的生态');
          expect(
            (await tester.runAsync(() => active.usageTotals()))!.attempts,
            0,
          );
          expect(tester.takeException(), isNull);
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          controller.dispose();
          await closeTestStore(tester, active);
        }
      },
    );
  }
}
