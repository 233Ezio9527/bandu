import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/ui/api_pool.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'ai_repository_test.dart' show MemoryVault;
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
    testWidgets('manual exact-model prices save without requests at $size', (
      tester,
    ) async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });
      final store = ReaderStore.forTest(NativeDatabase.memory());
      final repository = AiRepository(store);
      await repository.saveProfile(
        const ApiProfile(
          id: 'p',
          name: '价格',
          model: 'manual-model',
          baseUrl: 'https://example.invalid',
          isDefault: true,
        ),
      );
      try {
        await tester.pumpWidget(
          MaterialApp(
            home: ApiPoolPage(
              repository: repository,
              vault: MemoryVault()..values['p'] = 'synthetic-price-test',
              modelsRequestFactory: () =>
                  throw StateError('No metadata request'),
              requestFactory: () => throw StateError('No generation request'),
            ),
          ),
        );
        await settleDatabase(tester);
        await tester.tap(find.text('价格 · 默认'));
        await settleDatabase(tester);
        final expansion = find.text('单价与金额估算');
        await revealControl(tester, expansion);
        await tester.tap(expansion);
        await tester.pumpAndSettle();
        final enable = find.widgetWithText(SwitchListTile, '填写模型单价');
        await revealControl(tester, enable);
        await tester.tap(enable);
        await tester.pumpAndSettle();
        for (final entry in {
          'api-price-input': '2.5',
          'api-price-output': '8',
          'api-price-currency': 'usd',
        }.entries) {
          final field = find.byKey(ValueKey(entry.key));
          await revealControl(tester, field);
          await tester.enterText(field, entry.value);
        }
        FocusManager.instance.primaryFocus?.unfocus();
        await tester.pumpAndSettle();
        final save = find.widgetWithText(FilledButton, '保存接口');
        await revealControl(tester, save);
        await tester.tap(save);
        await settleDatabase(tester);
        await tester.runAsync(() async {
          final profile = (await repository.profiles()).single;
          expect(profile.matchingPricing!.model, 'manual-model');
          expect(profile.pricing!.currency, 'USD');
          expect(profile.pricing!.inputMicroPerMillion, 2500000);
          expect(profile.pricing!.outputMicroPerMillion, 8000000);
          expect((await store.usageTotals()).attempts, 0);
        });
        expect(tester.takeException(), isNull);
      } finally {
        await closeTestStore(tester, store);
      }
    });
  }
}
