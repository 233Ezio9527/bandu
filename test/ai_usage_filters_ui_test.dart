import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/ui/ai_usage_page.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'helpers/real_ui_wait.dart';
import 'helpers/reveal_control.dart';

Future<void> choose(WidgetTester tester, Finder dropdown, String label) async {
  await tester.ensureVisible(dropdown);
  await tester.pumpAndSettle();
  await tester.tap(dropdown);
  await tester.pumpAndSettle();
  if (find.text(label).evaluate().isEmpty) {
    await tester.scrollUntilVisible(
      find.text(label),
      label.startsWith('全部') ? -100 : 100,
      scrollable: find.byType(Scrollable).last,
      maxScrolls: 20,
    );
    await tester.pumpAndSettle();
  }
  final option = find.text(label).last;
  await tester.ensureVisible(option);
  await tester.pumpAndSettle();
  expect(option.hitTestable(), findsOneWidget);
  await tester.tap(option);
  await tester.pumpAndSettle();
}

void main() {
  for (final size in [
    const Size(393, 852),
    const Size(852, 393),
    const Size(800, 1280),
    const Size(1280, 800),
  ]) {
    testWidgets(
      'combined usage filters and book scope retain totals/rows at $size',
      (tester) async {
        await tester.binding.setSurfaceSize(size);
        addTearDown(() => tester.binding.setSurfaceSize(null));
        final store = ReaderStore.forTest(NativeDatabase.memory());
        addTearDown(store.close);
        final book = (await tester.runAsync(() async {
          final book = await store.addBook('本书', '/synthetic.txt'),
              other = await store.addBook('另书', '/other.txt');
          for (var i = 0; i < 4; i++) {
            final id = await store.beginUsageAttempt(
              bookId: i == 3 ? other : book,
              callId: 'seed-$i',
              attempt: 1,
              task: i == 2 ? 'explanation' : 'ideaSummary',
              profileId: i == 2 ? 'api-b' : 'api-a',
              profileName: i == 2 ? '乙' : '甲',
              model: '模型',
              inputBytes: 3,
              messageCount: 1,
              outputLimit: 64,
            );
            await store.updateUsageAttempt(
              id,
              outputBytes: 3,
              reportedTotal: [11, 7, 5, 13][i],
              state: 'complete',
            );
            if (i == 1) {
              await store.customStatement(
                'UPDATE ai_usage_attempts SET started=? WHERE id=?',
                [
                  DateTime.now()
                      .toUtc()
                      .subtract(const Duration(days: 40))
                      .toIso8601String(),
                  id,
                ],
              );
            }
          }
          return book;
        }))!;
        await tester.pumpWidget(
          MaterialApp(
            home: AiUsagePage(store: store, bookId: book),
          ),
        );
        await waitForRealUi(
          tester,
          () => find.text('接口报告 23 token').evaluate().isNotEmpty,
        );
        await tester.tap(find.byKey(const ValueKey('usage-filters')));
        await waitForRealUi(
          tester,
          () => find.text('筛选 AI 用量').evaluate().isNotEmpty,
        );
        await choose(
          tester,
          find.byKey(const ValueKey('usage-profile-filter')),
          '甲 · api-a',
        );
        await choose(
          tester,
          find.byKey(const ValueKey('usage-task-filter')),
          '灵感总结',
        );
        await choose(
          tester,
          find.byKey(const ValueKey('usage-date-filter-0')),
          '今天',
        );
        await tester.tap(find.byKey(const ValueKey('usage-filter-apply')));
        await tester.pumpAndSettle();
        await waitForRealUi(
          tester,
          () => find.text('接口报告 11 token').evaluate().isNotEmpty,
        );
        await revealControl(tester, find.byKey(const ValueKey('usage-row-1')));
        expect(find.byKey(const ValueKey('usage-row-1')), findsOneWidget);
        expect(find.byKey(const ValueKey('usage-row-2')), findsNothing);
        expect(find.byKey(const ValueKey('usage-row-3')), findsNothing);
        await revealControl(tester, find.text('全书库'), delta: -200);
        await tester.tap(find.text('全书库'));
        await waitForRealUi(
          tester,
          () => find.text('接口报告 24 token').evaluate().isNotEmpty,
        );
        await tester.tap(find.byKey(const ValueKey('usage-filters')));
        await waitForRealUi(
          tester,
          () => find.text('筛选 AI 用量').evaluate().isNotEmpty,
        );
        await choose(
          tester,
          find.byKey(const ValueKey('usage-profile-filter')),
          '全部接口',
        );
        await choose(
          tester,
          find.byKey(const ValueKey('usage-task-filter')),
          '全部任务',
        );
        await choose(
          tester,
          find.byKey(const ValueKey('usage-date-filter-1')),
          '全部日期',
        );
        await tester.tap(find.byKey(const ValueKey('usage-filter-apply')));
        await tester.pumpAndSettle();
        await waitForRealUi(
          tester,
          () => find.text('接口报告 36 token').evaluate().isNotEmpty,
        );
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox());
      },
    );
  }
}
