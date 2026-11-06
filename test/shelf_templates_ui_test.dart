import 'dart:io';
import 'dart:ui' show PointerDeviceKind;

import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/ai/templates.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/shelf_repository.dart';
import 'package:bandu_reader/ui/shelf_view.dart';
import 'package:bandu_reader/ui/companion_settings.dart';
import 'package:bandu_reader/ui/companion_templates.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'reading_workflow_test.dart' show settleDatabase;

Future<void> _reveal(
  WidgetTester tester,
  Finder finder, {
  double delta = 180,
}) async {
  await settleDatabase(tester);
  final list = find.byType(ListView);
  final scrollable = list.evaluate().isNotEmpty
      ? find.descendant(of: list.first, matching: find.byType(Scrollable)).first
      : find.byKey(const ValueKey('shelf-scroll'));
  if (finder.evaluate().isEmpty) {
    final actual = scrollable.evaluate().first.widget is Scrollable
        ? scrollable
        : find
              .descendant(of: scrollable, matching: find.byType(Scrollable))
              .first;
    await tester.scrollUntilVisible(finder, delta, scrollable: actual);
  }
  await tester.ensureVisible(finder);
  await settleDatabase(tester);
  await tester.ensureVisible(finder);
  await tester.pump(const Duration(milliseconds: 250));
}

void main() {
  for (final size in [
    const Size(393, 852),
    const Size(852, 393),
    const Size(800, 1280),
    const Size(1280, 800),
  ]) {
    testWidgets(
      'platform shelf drag, rename, tags and recycle fit $size',
      (tester) async {
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
          tester.view.resetViewInsets();
        });
        final store = ReaderStore.forTest(NativeDatabase.memory());
        final first = await store.addBook('银狐手记', 'first.txt'),
            second = await store.addBook('另一本书', 'second.txt');
        await store.setState(first, 'ready');
        await store.setState(second, 'ready');
        final repository = ShelfRepository(store, Directory.systemTemp);
        final nav = GlobalKey<NavigatorState>(),
            shelf = GlobalKey<ShelfViewState>();
        await tester.pumpWidget(
          MaterialApp(
            navigatorKey: nav,
            home: Scaffold(
              body: ShelfView(
                key: shelf,
                repository: repository,
                onOpen: (_) async {},
                canMutate: () => true,
              ),
            ),
          ),
        );
        await settleDatabase(tester);
        // Long-press drag the right cover in front of the left cover.
        final from = find.byKey(ValueKey('shelf-open-$first')),
            to = find.byKey(ValueKey('shelf-open-$second'));
        await _reveal(tester, from);
        await _reveal(tester, to);
        expect(from.hitTestable(), findsOneWidget);
        expect(to.hitTestable(), findsOneWidget);
        expect((await repository.page()).books.map((item) => item.book.id), [
          second,
          first,
        ]);
        final platform = Theme.of(tester.element(from)).platform;
        final gesture = await tester.startGesture(
          tester.getCenter(from),
          kind: platform == TargetPlatform.windows
              ? PointerDeviceKind.mouse
              : PointerDeviceKind.touch,
        );
        await tester.pump(const Duration(milliseconds: 650));
        await gesture.moveTo(tester.getCenter(to));
        await tester.pump(const Duration(milliseconds: 250));
        await gesture.up();
        await settleDatabase(tester);
        expect((await repository.page()).books.map((item) => item.book.id), [
          first,
          second,
        ]);
        await _reveal(tester, find.byTooltip('管理《银狐手记》'));
        await tester.tap(find.byTooltip('管理《银狐手记》'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('书名 / 分组 / 标签'));
        await settleDatabase(tester);
        tester.view.viewInsets = const FakeViewPadding(bottom: 160);
        await tester.pump();
        await _reveal(tester, find.byKey(const ValueKey('book-title')));
        await tester.enterText(
          find.byKey(const ValueKey('book-title')),
          '银狐新名',
        );
        await _reveal(tester, find.byKey(const ValueKey('book-group')));
        await tester.enterText(find.byKey(const ValueKey('book-group')), '*');
        await _reveal(tester, find.byKey(const ValueKey('book-tags')));
        await tester.enterText(
          find.byKey(const ValueKey('book-tags')),
          '种族，伏笔',
        );
        await _reveal(tester, find.text('保存书籍信息'));
        await tester.tap(find.text('保存书籍信息'));
        await settleDatabase(tester);
        tester.view.resetViewInsets();
        await tester.pump();
        expect((await repository.byId(first))!.tags, ['种族', '伏笔']);
        await _reveal(tester, find.byTooltip('管理《银狐新名》'));
        await tester.tap(find.byTooltip('管理《银狐新名》'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('移入回收站'));
        await tester.pumpAndSettle();
        await tester.tap(find.widgetWithText(FilledButton, '移入回收站'));
        await settleDatabase(tester);
        expect((await repository.page()).books.map((b) => b.book.id), [second]);
        nav.currentState!.push<void>(
          MaterialPageRoute(
            builder: (_) => Scaffold(
              appBar: AppBar(title: const Text('回收站')),
              body: ShelfView(
                repository: repository,
                onOpen: (_) async {},
                canMutate: () => true,
                trash: true,
              ),
            ),
          ),
        );
        await settleDatabase(tester);
        await _reveal(tester, find.byTooltip('管理《银狐新名》'));
        await tester.tap(find.byTooltip('管理《银狐新名》'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('恢复到书架'));
        await settleDatabase(tester);
        expect((await repository.byId(first))!.trashed, false);
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
        await store.close();
      },
      variant: const TargetPlatformVariant({
        TargetPlatform.windows,
        TargetPlatform.android,
      }),
    );

    testWidgets(
      'Android template save, copy and apply preserve access at $size',
      (tester) async {
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
          tester.view.resetViewInsets();
        });
        final store = ReaderStore.forTest(NativeDatabase.memory());
        // Use one executor for the actual preference workflow.
        final ai = AiRepository(store);
        final source = await store.addBook('当前书', 'a.txt'),
            target = await store.addBook('目标书', 'b.txt');
        await ai.saveSettings(
          source,
          const CompanionSettings(
            profileId: 'source',
            strict: false,
            historicalRead: true,
          ),
        );
        await ai.saveSettings(
          target,
          const CompanionSettings(
            profileId: 'target',
            strict: true,
            recall: false,
          ),
        );
        await tester.pumpWidget(
          MaterialApp(
            home: Builder(
              builder: (context) => Scaffold(
                body: TextButton(
                  onPressed: () => Navigator.push<void>(
                    context,
                    MaterialPageRoute(
                      builder: (_) =>
                          CompanionSettingsPage(repository: ai, bookId: source),
                    ),
                  ),
                  child: const Text('打开设置'),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('打开设置'));
        await settleDatabase(tester);
        final prompt = find.byKey(const ValueKey('common-companion-prompt'));
        await _reveal(tester, prompt);
        await tester.enterText(prompt, '重点关注种族生态');
        await _reveal(tester, find.text('模板 / 复制到其他书'));
        await tester.tap(find.text('模板 / 复制到其他书'));
        await settleDatabase(tester);
        expect(find.byType(CompanionTemplatesPage), findsOneWidget);
        await tester.enterText(
          find.byKey(const ValueKey('template-name')),
          '种族偏好',
        );
        await _reveal(tester, find.text('将当前偏好保存为模板'));
        await tester.tap(find.text('将当前偏好保存为模板'));
        await settleDatabase(tester);
        await tester.tap(find.byKey(const ValueKey('template-fields-confirm')));
        await settleDatabase(tester);
        expect(
          (await CompanionTemplateRepository(ai).list())['种族偏好']!.prompt,
          '重点关注种族生态',
        );
        await _reveal(tester, find.byKey(ValueKey('template-target-$target')));
        await tester.tap(find.byKey(ValueKey('template-target-$target')));
        await tester.pump();
        await _reveal(tester, find.text('复制当前偏好到所选 1 本书'));
        await tester.tap(find.text('复制当前偏好到所选 1 本书'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('确认复制'));
        await settleDatabase(tester);
        final copied = await ai.settings(target);
        expect(copied.prompt, '重点关注种族生态');
        expect(copied.profileId, 'target');
        expect(copied.strict, true);
        expect(copied.historicalRead, false);
        expect(copied.recall, false);
        await _reveal(
          tester,
          find.widgetWithText(ListTile, '种族偏好'),
          delta: -180,
        );
        await tester.tap(find.widgetWithText(ListTile, '种族偏好'));
        await settleDatabase(tester);
        await tester.tap(find.byKey(const ValueKey('template-fields-confirm')));
        await settleDatabase(tester);
        await _reveal(tester, find.text('保存本书设置'));
        await tester.tap(find.text('保存本书设置'));
        await settleDatabase(tester);
        expect((await ai.settings(source)).profileId, 'source');
        expect((await ai.settings(source)).strict, false);
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
        await store.close();
      },
      variant: const TargetPlatformVariant({TargetPlatform.android}),
    );
  }
}
