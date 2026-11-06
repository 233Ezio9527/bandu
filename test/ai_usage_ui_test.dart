import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/ui/ai_usage_page.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'helpers/real_ui_wait.dart';
import 'helpers/reveal_control.dart';

void main() {
  for (final size in [
    const Size(393, 852),
    const Size(852, 393),
    const Size(800, 1280),
    const Size(1280, 800),
  ]) {
    testWidgets(
      'usage scope and keyset pagination retain honest unknown counts at $size',
      (tester) async {
        await tester.binding.setSurfaceSize(size);
        addTearDown(() => tester.binding.setSurfaceSize(null));
        final store = ReaderStore.forTest(NativeDatabase.memory());
        addTearDown(store.close);
        final book = await tester.runAsync(() async {
          final book = await store.addBook('当前书籍', '/current.txt');
          final other = await store.addBook('其他书籍', '/other.txt');
          for (var i = 0; i < 66; i++) {
            final id = await store.beginUsageAttempt(
              bookId: i == 65 ? other : book,
              callId: 'call-$i',
              attempt: 1,
              task: 'explanation',
              profileId: 'api',
              profileName: '这是较长的接口名称用于布局测试',
              model: 'model-${'long-' * 20}$i',
              inputBytes: 30,
              messageCount: 2,
              outputLimit: 128,
            );
            await store.updateUsageAttempt(
              id,
              outputBytes: 12,
              reportedTotal: i == 0
                  ? null
                  : i == 65
                  ? 100
                  : 1,
              state: i == 0 ? 'failed' : 'complete',
            );
          }
          return book;
        });
        await tester.pumpWidget(
          MaterialApp(
            home: AiUsagePage(store: store, bookId: book),
          ),
        );
        await waitForRealUi(
          tester,
          () => find.text('接口报告 64 token').evaluate().isNotEmpty,
        );
        expect(find.text('1 次未返回有效总量 · 0 次进行中'), findsOneWidget);
        final scroll = find
            .descendant(
              of: find.byKey(const ValueKey('usage-list')),
              matching: find.byType(Scrollable),
            )
            .first;
        await tester.scrollUntilVisible(
          find.text('较早的记录'),
          600,
          scrollable: scroll,
          maxScrolls: 50,
        );
        await tester.pumpAndSettle();
        final next = find.widgetWithText(TextButton, '较早的记录');
        await tester.ensureVisible(next);
        await tester.pumpAndSettle();
        expect(next.hitTestable(), findsOneWidget);
        await tester.tap(next);
        await waitForRealUi(
          tester,
          () => find.byType(LinearProgressIndicator).evaluate().isEmpty,
        );
        await revealControl(tester, find.byKey(const ValueKey('usage-row-35')));
        await revealControl(tester, find.text('全书库'), delta: -200);
        await tester.tap(find.text('全书库'));
        await waitForRealUi(
          tester,
          () => find.text('接口报告 164 token').evaluate().isNotEmpty,
        );
        await revealControl(tester, find.text('其他书籍'));
        expect(find.text('其他书籍'), findsOneWidget);
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox());
      },
    );
  }
}
