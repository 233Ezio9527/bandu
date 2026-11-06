import 'package:bandu_reader/core/read_scope.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/core/text_filter_policy.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/ui/rule_templates_page.dart';
import 'package:bandu_reader/ui/reading_history_page.dart';
import 'package:bandu_reader/ui/reading_progress_dialog.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

Future<void> reveal(WidgetTester tester, Finder target) async {
  if (target.evaluate().isEmpty) {
    await tester.scrollUntilVisible(
      target,
      180,
      scrollable: find.byType(Scrollable).first,
      maxScrolls: 30,
    );
  } else {
    await tester.ensureVisible(target);
  }
  await tester.pumpAndSettle();
}

void main() {
  for (final platform in [TargetPlatform.windows, TargetPlatform.android]) {
    for (final size in [
      const Size(393, 852),
      const Size(852, 393),
      const Size(800, 1280),
      const Size(1280, 800),
    ]) {
      testWidgets(
        'templates save with keyboard, keyset selection, history clear and progress validation at $size / $platform',
        (tester) async {
          await tester.binding.setSurfaceSize(size);
          addTearDown(() => tester.binding.setSurfaceSize(null));
          addTearDown(tester.view.resetViewInsets);
          final store = ReaderStore.forTest(NativeDatabase.memory());
          try {
            final book = await store.addBook('历史书', '/one.txt');
            await store.addBlocks(book, [TextBlock(0, 0, '文' * 30000)]);
            await store.setState(book, 'ready');
            final rules = {
              'rules': [const TextFilterRule('旧广告').toJson()],
            };
            for (var i = 0; i < 21; i++) {
              await store.saveRuleTemplate(
                'filters',
                'T${i.toString().padLeft(2, '0')}',
                rules,
              );
            }
            RuleTemplateChoice? picked;
            final theme = ThemeData(platform: platform);
            await tester.pumpWidget(
              MaterialApp(
                theme: theme,
                home: Builder(
                  builder: (context) => Scaffold(
                    body: FilledButton(
                      onPressed: () async {
                        picked = await Navigator.push<RuleTemplateChoice>(
                          context,
                          MaterialPageRoute(
                            builder: (_) => RuleTemplatesPage(
                              store: store,
                              kind: 'filters',
                              draft: {
                                'rules': [const TextFilterRule('广告').toJson()],
                              },
                            ),
                          ),
                        );
                      },
                      child: const Text('模板入口'),
                    ),
                  ),
                ),
              ),
            );
            await tester.tap(find.text('模板入口'));
            await tester.pumpAndSettle();
            await tester.tap(find.text('将当前草稿保存为模板'));
            await tester.pumpAndSettle();
            tester.view.viewInsets = const FakeViewPadding(bottom: 160);
            await tester.pumpAndSettle();
            expect(tester.takeException(), isNull);
            await tester.enterText(find.byType(TextField), '通用广告');
            expect(
              find.widgetWithText(FilledButton, '保存模板').hitTestable(),
              findsOneWidget,
            );
            await tester.tap(find.widgetWithText(FilledButton, '保存模板'));
            await tester.pumpAndSettle();
            tester.view.resetViewInsets();
            await tester.pumpAndSettle();
            expect(await store.hasRuleTemplate('filters', '通用广告'), true);
            await tester.tap(find.text('下一页'));
            await tester.pumpAndSettle();
            await reveal(tester, find.text('通用广告'));
            final card = find.ancestor(
              of: find.text('通用广告'),
              matching: find.byType(Card),
            );
            final merge = find.descendant(
              of: card,
              matching: find.text('合并到草稿'),
            );
            await reveal(tester, merge);
            await tester.tap(merge);
            await tester.pumpAndSettle();
            expect(picked?.merge, true);
            expect(picked?.value.filters.single.text, '广告');

            for (var i = 0; i < 45; i++) {
              await store.recordReadingVisit(book, 'session-$i', i * 100);
            }
            await store.saveReadingState(book, const ReadingState(offset: 123));
            await store.markRead(book, [const SourceRange(0, 3)]);
            await tester.pumpWidget(
              MaterialApp(
                theme: theme,
                home: ReadingHistoryPage(
                  store: store,
                  bookId: book,
                  onOpen: (_) {},
                ),
              ),
            );
            await tester.pumpAndSettle();
            await tester.tap(find.text('较早记录'));
            await tester.pumpAndSettle();
            expect(find.text('每页最多 20 条 · 第 2 页'), findsOneWidget);
            await tester.tap(find.byTooltip('清空阅读历史'));
            await tester.pumpAndSettle();
            await tester.tap(find.text('取消'));
            await tester.pumpAndSettle();
            expect((await store.readingVisits(bookId: book)).length, 20);
            await tester.tap(find.byTooltip('清空阅读历史'));
            await tester.pumpAndSettle();
            await tester.tap(find.widgetWithText(FilledButton, '清空历史'));
            await tester.pumpAndSettle();
            expect(await store.readingVisits(bookId: book), isEmpty);
            expect((await store.readingState(book)).offset, 123);
            expect((await store.readStatistics(book)).units, 3);

            int? offset;
            await tester.pumpWidget(
              MaterialApp(
                theme: theme,
                home: Builder(
                  builder: (context) => Scaffold(
                    body: FilledButton(
                      onPressed: () async {
                        offset = await showReadingProgressDialog(
                          context,
                          position: 123,
                          units: 30000,
                        );
                      },
                      child: const Text('进度入口'),
                    ),
                  ),
                ),
              ),
            );
            await tester.tap(find.text('进度入口'));
            await tester.pumpAndSettle();
            await tester.enterText(
              find.byKey(const ValueKey('progress-percent')),
              'NaN',
            );
            await tester.tap(find.widgetWithText(FilledButton, '跳转'));
            await tester.pumpAndSettle();
            expect(find.text('请输入 0–100 之间的数字'), findsOneWidget);
            expect(offset, isNull);
            await tester.enterText(
              find.byKey(const ValueKey('progress-percent')),
              '100',
            );
            await tester.tap(find.widgetWithText(FilledButton, '跳转'));
            await tester.pumpAndSettle();
            expect(offset, 29999);
            expect(tester.takeException(), isNull);
          } finally {
            tester.view.resetViewInsets();
            await tester.pumpWidget(const SizedBox.shrink());
            await store.close();
          }
        },
      );
    }
  }
}
