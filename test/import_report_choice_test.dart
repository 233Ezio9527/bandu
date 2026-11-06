import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/ui/import_analysis_prompt.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'reading_workflow_test.dart' show settleDatabase, closeTestStore;

void main() {
  WidgetController.hitTestWarningShouldBeFatal = true;
  for (final size in [
    const Size(393, 852),
    const Size(852, 393),
    const Size(800, 1280),
    const Size(1280, 800),
  ]) {
    testWidgets(
      'import report choice is optional and opens local setup only at $size',
      (tester) async {
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });
        final store = ReaderStore.forTest(NativeDatabase.memory());
        try {
          final book = (await tester.runAsync(() async {
            await store.addBook('新导入书', '/synthetic.txt');
            return (await store.books()).single;
          }))!;
          var opened = 0, dismissed = 0, fullSetup = 0;
          await tester.pumpWidget(
            MaterialApp(
              home: Scaffold(
                body: Column(
                  children: [
                    ImportAnalysisPrompt(
                      store: store,
                      book: book,
                      onDismiss: () => dismissed++,
                      onFullSetup: () => fullSetup++,
                      onReportSetup: () => opened++,
                    ),
                    const Expanded(child: SizedBox()),
                  ],
                ),
              ),
            ),
          );
          await settleDatabase(tester);
          expect(opened, 0);
          await tester.tap(find.text('深度报告（可选）'));
          await tester.pumpAndSettle();
          expect(opened, 1);
          expect(dismissed, 1);
          expect(fullSetup, 0);
          expect(
            (await tester.runAsync(() => store.usageTotals()))!.attempts,
            0,
          );
          expect(await tester.runAsync(() => store.reports(book.id)), isEmpty);
          expect(tester.takeException(), isNull);
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          await closeTestStore(tester, store);
        }
      },
    );
  }
}
