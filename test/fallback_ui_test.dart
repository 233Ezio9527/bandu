import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/ui/companion_settings.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'helpers/real_ui_wait.dart';
import 'helpers/reveal_control.dart';

void main() {
  for (final platform in [TargetPlatform.android, TargetPlatform.windows]) {
    for (final size in [
      const Size(393, 852),
      const Size(852, 393),
      const Size(800, 1280),
      const Size(1280, 800),
    ]) {
      testWidgets(
        'book fallback defaults off, survives other edits and can be disabled at $size on $platform',
        (tester) async {
          await tester.binding.setSurfaceSize(size);
          addTearDown(() => tester.binding.setSurfaceSize(null));
          final store = ReaderStore.forTest(NativeDatabase.memory()),
              repository = AiRepository(store);
          late int book;
          try {
            await tester.runAsync(() async {
              book = await store.addBook('原创样本', '/mock.txt');
              await repository.saveProfile(
                const ApiProfile(
                  id: 'p',
                  name: '主接口',
                  baseUrl: 'https://primary.invalid',
                  model: 'primary-model',
                  isDefault: true,
                ),
              );
              await repository.saveProfile(
                const ApiProfile(
                  id: 'b',
                  name: '备用接口',
                  baseUrl: 'https://backup.invalid',
                  model: 'backup-model',
                ),
              );
              await repository.saveSettings(
                book,
                const CompanionSettings(profileId: 'p'),
              );
            });
            await tester.pumpWidget(
              MaterialApp(
                theme: ThemeData(platform: platform),
                home: Builder(
                  builder: (context) => Scaffold(
                    body: FilledButton(
                      onPressed: () => Navigator.push<void>(
                        context,
                        MaterialPageRoute(
                          builder: (_) => CompanionSettingsPage(
                            repository: repository,
                            bookId: book,
                          ),
                        ),
                      ),
                      child: const Text('本书设置'),
                    ),
                  ),
                ),
              ),
            );
            Future<void> open() async {
              await tester.pumpAndSettle();
              expect(find.text('本书设置').hitTestable(), findsOneWidget);
              await tester.tap(find.text('本书设置'));
              await waitForRealUi(
                tester,
                () => find.text('备用 API（默认关闭）').evaluate().isNotEmpty,
              );
              await tester.pumpAndSettle();
            }

            Finder fallback() => find.widgetWithText(
              DropdownButtonFormField<String>,
              '备用 API（默认关闭）',
            );
            await open();
            expect(
              tester
                  .widget<DropdownButtonFormField<String>>(fallback())
                  .initialValue,
              '',
            );
            await revealControl(tester, fallback());
            await tester.tap(fallback());
            await tester.pumpAndSettle();
            await tester.tap(find.text('备用接口 · backup-model').last);
            await tester.pumpAndSettle();
            final tone = find.widgetWithText(ChoiceChip, '客观讲解');
            await revealControl(tester, tone);
            await tester.tap(tone);
            final save = find.widgetWithText(FilledButton, '保存本书设置');
            await revealControl(tester, save);
            await tester.tap(save);
            await waitForRealUi(
              tester,
              () => find.text('本书设置').evaluate().isNotEmpty,
            );
            var saved = (await tester.runAsync(
              () => repository.settings(book),
            ))!;
            expect(saved.profileId, 'p');
            expect(saved.fallbackProfileId, 'b');
            expect(saved.tone, '客观讲解');
            await open();
            expect(
              tester
                  .widget<DropdownButtonFormField<String>>(fallback())
                  .initialValue,
              'b',
            );
            await revealControl(tester, fallback());
            await tester.tap(fallback());
            await tester.pumpAndSettle();
            await tester.tap(find.text('关闭，仅按原接口重试').last);
            await tester.pumpAndSettle();
            await revealControl(tester, save);
            await tester.tap(save);
            await waitForRealUi(
              tester,
              () => find.text('本书设置').evaluate().isNotEmpty,
            );
            saved = (await tester.runAsync(() => repository.settings(book)))!;
            expect(saved.fallbackProfileId, isNull);
            expect(saved.profileId, 'p');
            expect((await tester.runAsync(store.usageTotals))!.attempts, 0);
            expect(tester.takeException(), isNull);
          } finally {
            await tester.pumpWidget(const SizedBox.shrink());
            await tester.pumpAndSettle();
            await tester.runAsync(store.close);
          }
        },
      );
    }
  }
}
