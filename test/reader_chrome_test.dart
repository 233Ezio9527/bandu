import 'dart:io';

import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/shelf_repository.dart';
import 'package:bandu_reader/main.dart';
import 'package:bandu_reader/ui/continuous_reader.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'helpers/real_ui_wait.dart';
import 'helpers/reveal_control.dart';
import 'ai_repository_test.dart' show MemoryVault;
import 'reading_workflow_test.dart' show settleDatabase;

void main() {
  for (final platform in [TargetPlatform.android, TargetPlatform.windows]) {
    for (final size in [
      const Size(393, 852),
      const Size(852, 393),
      const Size(800, 1280),
      const Size(1280, 800),
    ]) {
      testWidgets(
        'chrome collapse keeps reader and both quick entries at $size / $platform',
        (tester) async {
          await tester.binding.setSurfaceSize(size);
          if (platform == TargetPlatform.android) {
            tester.view.padding = const FakeViewPadding(top: 24, bottom: 24);
          }
          addTearDown(() async {
            tester.view.resetPadding();
            await tester.binding.setSurfaceSize(null);
          });
          final store = ReaderStore.forTest(NativeDatabase.memory());
          final root = (await tester.runAsync(() async {
            final parent = Directory('D:/codex-toolchains/temp/bandu');
            await parent.create(recursive: true);
            return parent.createTemp('chrome-ui-v040-');
          }))!;
          addTearDown(() async {
            if (!root.path
                .replaceAll('\\', '/')
                .contains('/temp/bandu/chrome-ui-v040-')) {
              throw StateError('Unexpected test root');
            }
            await tester.runAsync(() => root.delete(recursive: true));
          });
          final book = await store.addBook('沉浸测试', '/synthetic.txt'),
              other = await store.addBook('其他书', '/other.txt');
          await store.addBlocks(book, [TextBlock(0, 0, '银狐等候旅人。\n' * 200)]);
          await store.setState(book, 'ready');
          await tester.pumpWidget(
            BanduApp(
              store: store,
              library: Directory('${root.path}/originals'),
              vault: MemoryVault(),
            ),
          );
          await settleDatabase(tester);
          await revealControl(tester, find.text('沉浸测试'));
          await tester.tap(find.text('沉浸测试'));
          await waitForRealUi(
            tester,
            () =>
                find.byType(ContinuousReader).evaluate().isNotEmpty &&
                find.byTooltip('收起阅读栏').hitTestable().evaluate().isNotEmpty,
          );
          await tester.pumpAndSettle();
          final before = tester.state(find.byType(ContinuousReader));
          await tester.tap(
            find.byKey(const ValueKey('collapse-companion-panel')),
          );
          await settleDatabase(tester);
          expect(
            find.byKey(const ValueKey('expand-companion-panel')).hitTestable(),
            findsOneWidget,
          );
          await tester.tap(
            find.byKey(const ValueKey('expand-companion-panel')),
          );
          await tester.pumpAndSettle();
          await tester.tap(
            find.byKey(const ValueKey('collapse-reader-toolbar')),
          );
          await settleDatabase(tester);
          expect(
            find.byKey(const ValueKey('expand-reader-toolbar')).hitTestable(),
            findsOneWidget,
          );
          await tester.tap(find.byKey(const ValueKey('expand-reader-toolbar')));
          await tester.pumpAndSettle();
          await tester.tap(find.byKey(const ValueKey('toggle-reading-chrome')));
          await settleDatabase(tester);
          expect(find.byTooltip('更多'), findsNothing);
          expect(find.byTooltip('章节目录'), findsNothing);
          expect(find.byTooltip('上一章'), findsNothing);
          expect(find.byTooltip('展开阅读栏').hitTestable(), findsOneWidget);
          expect(
            find.byKey(const ValueKey('explain-visible')).hitTestable(),
            findsOneWidget,
          );
          expect(
            find.byKey(const ValueKey('book-ideas')).hitTestable(),
            findsOneWidget,
          );
          expect(
            identical(before, tester.state(find.byType(ContinuousReader))),
            true,
          );
          final repository = ShelfRepository(store, root);
          expect((await repository.experience(book)).chromeHidden, true);
          expect((await repository.experience(other)).chromeHidden, false);
          await tester.tap(find.byKey(const ValueKey('toggle-reading-chrome')));
          await settleDatabase(tester);
          expect(find.byTooltip('章节目录').hitTestable(), findsOneWidget);
          expect(
            identical(before, tester.state(find.byType(ContinuousReader))),
            true,
          );
          expect((await repository.experience(book)).chromeHidden, false);
          expect((await store.usageTotals()).attempts, 0);
          expect(tester.takeException(), isNull);
          await tester.pumpWidget(const SizedBox.shrink());
          await store.close();
        },
        variant: TargetPlatformVariant({platform}),
      );
    }
  }
}
