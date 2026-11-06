import 'dart:io';

import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/ui/api_pool.dart';
import 'package:bandu_reader/ui/companion_settings.dart';
import 'package:bandu_reader/ui/explanation_view.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'ai_repository_test.dart' show MemoryVault;
import 'helpers/reveal_control.dart';

Future<void> settle(WidgetTester tester) async {
  await tester.runAsync(
    () => Future<void>.delayed(const Duration(milliseconds: 150)),
  );
  await tester.pumpAndSettle();
}

void main() {
  testWidgets(
    'history uses bounded keyset pages and can return to newer versions',
    (tester) async {
      late Directory temp;
      late ReaderStore store;
      late AiRepository repository;
      late int id;
      await tester.runAsync(() async {
        temp = await Directory.systemTemp.createTemp('bandu-history-');
        store = ReaderStore(File('${temp.path}/reader.sqlite'));
        repository = AiRepository(store);
        id = await store.addBook('历史测试', 'test.txt');
        await store.addBlocks(id, [const TextBlock(0, 0, '测试原文')]);
        const profile = ApiProfile(
          id: 'test',
          name: '测试接口',
          baseUrl: 'https://example.com',
          model: 'test',
        );
        for (var i = 0; i < 21; i++) {
          final row = await repository.create(
            await store.selection(id, 0, 4),
            profile,
            const CompanionSettings(),
          );
          await repository.save(
            row.update(content: '解释 $i', status: 'complete'),
          );
        }
      });
      try {
        await tester.pumpWidget(
          MaterialApp(
            home: ExplanationHistoryPage(
              repository: repository,
              bookId: id,
              onRegenerate: (_) {},
            ),
          ),
        );
        for (
          var i = 0;
          i < 30 && find.text('#21 · 已完成 · 测试接口').evaluate().isEmpty;
          i++
        ) {
          await settle(tester);
        }
        expect(find.text('#21 · 已完成 · 测试接口'), findsOneWidget);
        await tester.scrollUntilVisible(find.text('较早的解释'), 500);
        await tester.pumpAndSettle();
        await tester.tap(find.text('较早的解释'));
        for (
          var i = 0;
          i < 30 && find.text('#1 · 已完成 · 测试接口').evaluate().isEmpty;
          i++
        ) {
          await settle(tester);
        }
        expect(find.text('#1 · 已完成 · 测试接口'), findsOneWidget);
        expect(find.text('#21 · 已完成 · 测试接口'), findsNothing);
        await tester.ensureVisible(find.text('较新的解释'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('较新的解释'));
        for (
          var i = 0;
          i < 30 && find.text('#21 · 已完成 · 测试接口').evaluate().isEmpty;
          i++
        ) {
          await settle(tester);
        }
        expect(find.text('#21 · 已完成 · 测试接口'), findsOneWidget);
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.runAsync(() async {
          await store.close();
          await temp.delete(recursive: true);
        });
      }
    },
  );
  for (final size in [
    const Size(393, 852),
    const Size(852, 393),
    const Size(800, 1280),
    const Size(1280, 800),
  ]) {
    testWidgets('API pool and per-book companion settings fit $size', (
      tester,
    ) async {
      await tester.binding.setSurfaceSize(size);
      addTearDown(() => tester.binding.setSurfaceSize(null));
      late Directory temp;
      late ReaderStore store;
      late AiRepository repository;
      late int id;
      await tester.runAsync(() async {
        temp = await Directory.systemTemp.createTemp('bandu-ai-ui-');
        store = ReaderStore(File('${temp.path}/reader.sqlite'));
        repository = AiRepository(store);
        id = await store.addBook('书', 'test.txt');
        await repository.saveProfile(
          const ApiProfile(
            id: 'deepseek',
            name: 'DeepSeek',
            baseUrl: 'https://api.deepseek.com',
            model: 'deepseek-v4-flash',
            isDefault: true,
          ),
        );
      });
      await tester.pumpWidget(
        MaterialApp(
          home: ApiPoolPage(repository: repository, vault: MemoryVault()),
        ),
      );
      await settle(tester);
      await tester.tap(find.text('DeepSeek · 默认'));
      await tester.pumpAndSettle();
      await revealControl(
        tester,
        find.widgetWithText(TextField, 'API 密钥 · 留空保留原密钥'),
      );
      expect(
        find.widgetWithText(TextField, 'API 密钥 · 留空保留原密钥'),
        findsOneWidget,
      );
      expect(
        tester
            .widget<TextField>(
              find.widgetWithText(TextField, 'API 密钥 · 留空保留原密钥'),
            )
            .obscureText,
        true,
      );
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
      await tester.pumpWidget(
        MaterialApp(
          home: CompanionSettingsPage(repository: repository, bookId: id),
        ),
      );
      await settle(tester);
      for (var i = 0; i < 100 && find.text('严格防剧透').evaluate().isEmpty; i++) {
        await settle(tester);
      }
      expect(find.text('严格防剧透'), findsOneWidget);
      expect(
        tester
            .widget<SwitchListTile>(
              find.byKey(const ValueKey('strict-spoilers')),
            )
            .value,
        true,
      );
      await revealControl(tester, find.text('语言辅助'));
      await tester.tap(find.text('语言辅助'));
      await tester.pumpAndSettle();
      final input = find.byType(TextField);
      await revealControl(tester, input);
      await tester.enterText(input, '重点关注动物种族');
      final button = find.text('保存本书设置');
      await revealControl(tester, button);
      await tester.tap(button);
      await settle(tester);
      await tester.runAsync(() async {
        final settings = await repository.settings(id);
        expect(settings.profileId, 'deepseek');
        expect(settings.intents, contains('语言辅助'));
        expect(settings.prompt, '重点关注动物种族');
      });
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(() async {
        await store.close();
        await temp.delete(recursive: true);
      });
    });
  }
}
