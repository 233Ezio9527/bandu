import 'package:bandu_reader/ai/model_list.dart';
import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/ui/api_pool.dart';
import 'package:bandu_reader/ui/model_picker_page.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'ai_repository_test.dart' show MemoryVault;
import 'conversation_test.dart' show DelayedVault;
import 'helpers/reveal_control.dart';
import 'reading_workflow_test.dart' show closeTestStore, settleDatabase;

class _Models extends ModelListRequest {
  _Models(this.capture);
  final void Function(ApiProfile, String) capture;
  @override
  Future<List<AvailableModel>> fetch(
    ApiProfile profile,
    String key, {
    Uri? testEndpoint,
  }) async {
    capture(profile, key);
    return List.generate(
      1000,
      (n) => AvailableModel(
        'model-${n.toString().padLeft(4, '0')}',
        name: '模型 $n',
        owner: 'synthetic',
      ),
    );
  }
}

const _profile = ApiProfile(
  id: 'p',
  name: '元数据测试接口',
  baseUrl: 'https://example.invalid/v1',
  model: 'manual-model',
  isDefault: true,
);

void main() {
  WidgetController.hitTestWarningShouldBeFatal = true;
  for (final size in [
    const Size(393, 852),
    const Size(852, 393),
    const Size(800, 1280),
    const Size(1280, 800),
  ]) {
    testWidgets(
      'explicit model lookup stays lazy, filters and saves at $size',
      (tester) async {
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1;
        tester.view.viewInsets = FakeViewPadding(
          bottom: size.width < 900 ? 180 : 0,
        );
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
          tester.view.resetViewInsets();
        });
        final store = ReaderStore.forTest(NativeDatabase.memory());
        final repository = AiRepository(store),
            vault = MemoryVault()..values['p'] = 'test-models-only';
        var calls = 0;
        await repository.saveProfile(_profile);
        try {
          await tester.pumpWidget(
            MaterialApp(
              home: ApiPoolPage(
                repository: repository,
                vault: vault,
                modelsRequestFactory: () => _Models((profile, key) {
                  calls++;
                  expect(profile.id, 'p');
                  expect(key, 'test-models-only');
                }),
                requestFactory: () => throw StateError(
                  'Model discovery must not create a generation request',
                ),
              ),
            ),
          );
          await settleDatabase(tester);
          await tester.tap(find.text('${_profile.name} · 默认'));
          await settleDatabase(tester);
          expect(calls, 0);
          final fetch = find.byKey(const ValueKey('fetch-api-models'));
          await revealControl(tester, fetch);
          await tester.tap(fetch);
          await settleDatabase(tester);
          expect(calls, 1);
          expect(find.byType(ModelPickerPage), findsOneWidget);
          expect(find.byType(ListTile).evaluate().length, lessThan(50));
          await tester.enterText(
            find.byKey(const ValueKey('model-search')),
            'model-0999',
          );
          await tester.pumpAndSettle();
          final choice = find.byKey(const ValueKey('model-choice-model-0999'));
          await tester.ensureVisible(choice);
          await tester.pumpAndSettle();
          await tester.tap(choice);
          await settleDatabase(tester);
          expect(
            tester
                .widget<TextField>(find.byKey(const ValueKey('api-model')))
                .controller!
                .text,
            'model-0999',
          );
          await tester.runAsync(() async {
            expect((await repository.profiles()).single.model, 'manual-model');
            expect((await store.usageTotals()).attempts, 0);
          });
          FocusManager.instance.primaryFocus?.unfocus();
          await tester.pumpAndSettle();
          final save = find.widgetWithText(FilledButton, '保存接口');
          await revealControl(tester, save);
          await tester.tap(save);
          await settleDatabase(tester);
          await tester.runAsync(() async {
            expect((await repository.profiles()).single.model, 'model-0999');
          });
          expect(calls, 1);
          expect(tester.takeException(), isNull);
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pumpAndSettle();
          await closeTestStore(tester, store);
        }
      },
    );
  }
  testWidgets(
    'Android background during credential lookup requires an explicit new click even after resume',
    (tester) async {
      final store = ReaderStore.forTest(NativeDatabase.memory()),
          vault = DelayedVault();
      final repository = AiRepository(store);
      var calls = 0;
      await repository.saveProfile(_profile);
      try {
        await tester.pumpWidget(
          MaterialApp(
            home: ApiPoolPage(
              repository: repository,
              vault: vault,
              modelsRequestFactory: () => _Models((_, _) {
                calls++;
              }),
            ),
          ),
        );
        await settleDatabase(tester);
        await tester.tap(find.text('${_profile.name} · 默认'));
        await settleDatabase(tester);
        final fetch = find.byKey(const ValueKey('fetch-api-models'));
        await revealControl(tester, fetch);
        await tester.tap(fetch);
        await tester.pump();
        expect(vault.ready.isCompleted, true);
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.inactive,
        );
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.inactive,
        );
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        vault.release.complete('test-models-only');
        await settleDatabase(tester);
        expect(calls, 0);
        expect(find.byType(ModelPickerPage), findsNothing);
        await revealControl(tester, fetch);
        await tester.tap(fetch);
        await settleDatabase(tester);
        expect(calls, 1);
        expect(find.byType(ModelPickerPage), findsOneWidget);
        expect(tester.takeException(), isNull);
      } finally {
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
        await closeTestStore(tester, store);
      }
    },
    variant: const TargetPlatformVariant({TargetPlatform.android}),
  );
}
