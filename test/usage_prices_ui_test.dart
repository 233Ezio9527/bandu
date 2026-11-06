import 'package:bandu_reader/ai/pricing.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/ui/ai_usage_page.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'helpers/reveal_control.dart';
import 'reading_workflow_test.dart' show closeTestStore, settleDatabase;

void main() {
  WidgetController.hitTestWarningShouldBeFatal = true;
  for (final size in [
    const Size(393, 852),
    const Size(852, 393),
    const Size(800, 1280),
    const Size(1280, 800),
  ]) {
    testWidgets(
      'split counts, historical amounts and unknown coverage fit $size',
      (tester) async {
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });
        final store = ReaderStore.forTest(NativeDatabase.memory());
        final book = await store.addBook('合成费用样本', '/synthetic.txt');
        try {
          for (var n = 0; n < 3; n++) {
            final row = await store.beginUsageAttempt(
              bookId: book,
              callId: 'test-$n',
              attempt: 1,
              task: 'explanation',
              profileId: 'p',
              profileName: '合成接口',
              model: 'm',
              inputBytes: 12,
              messageCount: 1,
              outputLimit: 128,
              pricing: n == 2
                  ? null
                  : ApiPricing(
                      model: 'm',
                      currency: n == 0 ? 'CNY' : 'USD',
                      inputMicroPerMillion: 2000000,
                      outputMicroPerMillion: 3000000,
                    ),
            );
            await store.updateUsageAttempt(
              row,
              outputBytes: 6,
              reportedTotal: 120,
              reportedInput: n == 2 ? null : 100,
              reportedOutput: n == 2 ? null : 20,
              reportedCachedInput: n == 2 ? null : 60,
              state: 'complete',
            );
          }
          await tester.pumpWidget(
            MaterialApp(
              home: AiUsagePage(store: store, bookId: book),
            ),
          );
          await settleDatabase(tester);
          expect(find.text('按保存单价估算 0.000260 CNY · 1 次尝试'), findsOneWidget);
          expect(find.text('按保存单价估算 0.000260 USD · 1 次尝试'), findsOneWidget);
          expect(find.text('1 次单价或用量统计不完整／不一致，未计入金额'), findsOneWidget);
          final row = find.byKey(const ValueKey('usage-row-1'));
          await revealControl(tester, row);
          expect(
            find.descendant(
              of: row,
              matching: find.text('接口输入 100 · 输出 20 token'),
            ),
            findsOneWidget,
          );
          expect(
            find.descendant(
              of: row,
              matching: find.text('其中缓存输入 60 token（已包含在输入中）'),
            ),
            findsOneWidget,
          );
          expect(
            find.descendant(
              of: row,
              matching: find.text('按本次保存单价估算 0.000260 CNY'),
            ),
            findsOneWidget,
          );
          expect(tester.takeException(), isNull);
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pumpAndSettle();
          await closeTestStore(tester, store);
        }
      },
    );
  }
}
