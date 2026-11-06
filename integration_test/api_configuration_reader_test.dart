import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/ai/model_list.dart';
import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/ai/task_routes.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/library_backup.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/ui/api_pool.dart';
import 'package:bandu_reader/ui/companion_settings.dart';
import 'package:bandu_reader/ui/model_picker_page.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import '../test/ai_repository_test.dart' show MemoryVault;
import '../test/helpers/reveal_control.dart';
import 'analysis_reader_test.dart' show until, screenshot;

class _Models extends ModelListRequest {
  _Models(this.onFetch);
  final void Function() onFetch;
  @override
  Future<List<AvailableModel>> fetch(
    ApiProfile profile,
    String key, {
    Uri? testEndpoint,
  }) async {
    expect(key, 'synthetic-model-metadata-only');
    onFetch();
    return List.generate(
      1000,
      (n) => AvailableModel(
        'synthetic-${n.toString().padLeft(4, '0')}',
        name: '本地测试模型 $n',
      ),
    );
  }
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  WidgetController.hitTestWarningShouldBeFatal = true;
  testWidgets(
    'native configuration preserves preferences, exact model prices and backup without AI calls',
    (tester) async {
      const output = String.fromEnvironment('BANDU_TEST_OUTPUT');
      final root = await Directory(output).createTemp('api-config-v032-'),
          capture = GlobalKey();
      final original = File('${root.path}/originals/book.txt');
      await original.parent.create(recursive: true);
      const text = '银狐站在石桥旁。未读的故事仍然保留。';
      await original.writeAsString(text);
      final sourceHash = (await sha256.bind(original.openRead()).first)
              .toString(),
          store = ReaderStore(File('${root.path}/reader.sqlite'));
      final ai = AiRepository(store),
          vault = MemoryVault()..values['p'] = 'synthetic-model-metadata-only';
      var metadataCalls = 0;
      tester.testTextInput.register();
      try {
        final book = await store.addBook('配置原生样本', original.path);
        await store.addBlocks(book, [const TextBlock(0, 0, text)]);
        await store.setState(book, 'ready');
        await ai.saveProfile(
          const ApiProfile(
            id: 'p',
            name: '本地配置测试',
            baseUrl: 'https://example.invalid/v1',
            model: 'manual-model',
            isDefault: true,
          ),
        );
        await ai.saveSettings(book, const CompanionSettings(prompt: '关注动物种族'));
        Widget app(Widget home) => RepaintBoundary(
          key: capture,
          child: MaterialApp(home: home),
        );
        await tester.pumpWidget(
          app(CompanionSettingsPage(repository: ai, bookId: book)),
        );
        final open = find.byKey(const ValueKey('task-prompts'));
        await until(tester, () async => open.evaluate().isNotEmpty);
        await revealControl(tester, open);
        await tester.tap(open);
        await tester.pumpAndSettle();
        final prompt = find.byKey(const ValueKey('task-prompt-explanation'));
        await revealControl(tester, prompt);
        await tester.enterText(prompt, '先解释人物动机，再说明哪些结论只是推测。');
        FocusManager.instance.primaryFocus?.unfocus();
        await tester.pumpAndSettle();
        await screenshot(capture, '${root.path}/task-prompts.png');
        await tester.tap(find.widgetWithText(TextButton, '保存'));
        await tester.pumpAndSettle();
        expect((await ai.settings(book)).taskPrompts, isEmpty);
        final saveBook = find.text('保存本书设置');
        await revealControl(tester, saveBook);
        await tester.tap(saveBook);
        await until(
          tester,
          () async => (await ai.settings(book)).taskPrompts.isNotEmpty,
        );
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
        await tester.pumpWidget(
          app(
            ApiPoolPage(
              repository: ai,
              vault: vault,
              modelsRequestFactory: () => _Models(() => metadataCalls++),
              requestFactory: () =>
                  throw StateError('No real AI in native configuration test'),
            ),
          ),
        );
        await until(
          tester,
          () async => find.text('本地配置测试 · 默认').evaluate().isNotEmpty,
        );
        await tester.tap(find.text('本地配置测试 · 默认'));
        await tester.pumpAndSettle();
        final fetch = find.byKey(const ValueKey('fetch-api-models'));
        await revealControl(tester, fetch);
        expect(metadataCalls, 0);
        await tester.tap(fetch);
        await until(
          tester,
          () async => find.byType(ModelPickerPage).evaluate().isNotEmpty,
        );
        await tester.enterText(
          find.byKey(const ValueKey('model-search')),
          'synthetic-0999',
        );
        await tester.pumpAndSettle();
        await screenshot(capture, '${root.path}/model-picker.png');
        await tester.tap(
          find.byKey(const ValueKey('model-choice-synthetic-0999')),
        );
        await tester.pumpAndSettle();
        expect((await ai.profiles()).single.model, 'manual-model');
        final prices = find.text('单价与金额估算');
        await revealControl(tester, prices);
        await tester.tap(prices);
        await tester.pumpAndSettle();
        final enable = find.widgetWithText(SwitchListTile, '填写模型单价');
        await revealControl(tester, enable);
        await tester.tap(enable);
        await tester.pumpAndSettle();
        for (final entry in {
          'api-price-model': 'synthetic-0999',
          'api-price-input': '2.5',
          'api-price-output': '8',
        }.entries) {
          final field = find.byKey(ValueKey(entry.key));
          await revealControl(tester, field);
          await tester.enterText(field, entry.value);
        }
        FocusManager.instance.primaryFocus?.unfocus();
        await tester.pumpAndSettle();
        await screenshot(capture, '${root.path}/manual-prices.png');
        final save = find.widgetWithText(FilledButton, '保存接口');
        await revealControl(tester, save);
        await tester.tap(save);
        await until(
          tester,
          () async => (await ai.profiles()).single.matchingPricing != null,
        );
        final settings = await ai.settings(book),
            profile = (await ai.profiles()).single;
        expect(settings.strict, true);
        expect(settings.promptForTask(AiTask.explanation), contains('人物动机'));
        expect(settings.promptForTask(AiTask.analysis), '关注动物种族');
        expect(profile.model, 'synthetic-0999');
        expect(profile.matchingPricing!.inputMicroPerMillion, 2500000);
        expect(profile.matchingPricing!.outputMicroPerMillion, 8000000);
        expect((await store.usageTotals()).attempts, 0);
        expect(await store.readRanges(book, 0, text.length), isEmpty);
        final backup = LibraryBackup(store, root, root);
        final archive = await backup.create(
          Directory('${root.path}/.maintenance/copy'),
        );
        final preview = await backup.inspect(archive);
        final restored = ReaderStore(
          File('${preview.directory}/reader.sqlite'),
        );
        try {
          final copied = AiRepository(restored);
          expect((await copied.profiles()).single.toJson(), profile.toJson());
          expect((await copied.settings(book)).toJson(), settings.toJson());
          expect(
            await Directory('${preview.directory}/secrets').exists(),
            false,
          );
        } finally {
          await restored.close();
        }
        expect(
          (await sha256.bind(original.openRead()).first).toString(),
          sourceHash,
        );
        await File('${root.path}/result.json').writeAsString(
          jsonEncode({
            'version': '0.32.0',
            'metadataCalls': metadataCalls,
            'realGenerationRequests': 0,
            'sourceSha256': sourceHash,
            'taskPromptsSaved': true,
            'strictScopeUnchanged': true,
            'priceExactModel': profile.model,
            'priceInputs': profile.pricing!.toJson(),
            'backupRoundTrip': true,
            'keysExcluded': true,
            'allModels': 1000,
            'filterSelected': 'synthetic-0999',
            'mode': 'Windows Profile software rendering',
          }),
        );
      } catch (error) {
        await File('${root.path}/error.txt').writeAsString('$error');
        try {
          await screenshot(capture, '${root.path}/error.png');
        } catch (_) {}
        rethrow;
      } finally {
        tester.testTextInput.unregister();
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
        await store.close();
      }
    },
  );
}
