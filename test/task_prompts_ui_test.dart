import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/ai/task_routes.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/ui/companion_settings.dart';
import 'package:bandu_reader/ui/task_prompts_page.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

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
    testWidgets(
      'task preference switching retains drafts and requires book save at $size',
      (tester) async {
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });
        final store = ReaderStore.forTest(NativeDatabase.memory());
        final repository = AiRepository(store);
        final book = await store.addBook('独立偏好', '/synthetic.txt');
        await repository.saveSettings(
          book,
          const CompanionSettings(prompt: '共同偏好'),
        );
        try {
          await tester.pumpWidget(
            MaterialApp(
              home: CompanionSettingsPage(repository: repository, bookId: book),
            ),
          );
          await settleDatabase(tester);
          final open = find.byKey(const ValueKey('task-prompts'));
          await revealControl(tester, open);
          await tester.tap(open);
          await tester.pumpAndSettle();
          expect(find.byType(TaskPromptsPage), findsOneWidget);
          final input = find.byKey(const ValueKey('task-prompt-explanation'));
          await revealControl(tester, input);
          await tester.enterText(input, '侧重人物动机');
          FocusManager.instance.primaryFocus?.unfocus();
          await tester.pumpAndSettle();
          final dropdown = find.byKey(const ValueKey('task-prompt-task'));
          await revealControl(tester, dropdown);
          await tester.tap(dropdown);
          await tester.pumpAndSettle();
          final option = find.text(AiTask.analysis.label).last;
          await tester.ensureVisible(option);
          await tester.pumpAndSettle();
          await tester.tap(option);
          await tester.pumpAndSettle();
          final analysis = find.byKey(const ValueKey('task-prompt-analysis'));
          await revealControl(tester, analysis);
          await tester.enterText(analysis, '关注种族生态');
          FocusManager.instance.primaryFocus?.unfocus();
          await tester.pumpAndSettle();
          await tester.tap(find.widgetWithText(TextButton, '保存'));
          await tester.pumpAndSettle();
          await tester.runAsync(() async {
            expect((await repository.settings(book)).taskPrompts, isEmpty);
          });
          final save = find.text('保存本书设置');
          await revealControl(tester, save);
          await tester.tap(save);
          await settleDatabase(tester);
          await tester.runAsync(() async {
            final saved = await repository.settings(book);
            expect(saved.prompt, '共同偏好');
            expect(saved.strict, true);
            expect(saved.taskPrompts, {
              AiTask.explanation: '侧重人物动机',
              AiTask.analysis: '关注种族生态',
            });
            expect((await store.usageTotals()).attempts, 0);
          });
          expect(tester.takeException(), isNull);
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pumpAndSettle();
          await closeTestStore(tester, store);
        }
      },
    );
  }
}
