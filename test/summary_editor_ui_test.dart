import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/ideas/repository.dart';
import 'package:bandu_reader/ui/summary_editor.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'summary_edits_test.dart' show seedSummary;
import 'reading_workflow_test.dart' show settleDatabase, closeTestStore;
import 'helpers/reveal_control.dart';

void main() {
  WidgetController.hitTestWarningShouldBeFatal = true;
  for (final size in [
    const Size(393, 852),
    const Size(852, 393),
    const Size(800, 1280),
    const Size(1280, 800),
  ]) {
    testWidgets(
      'summary edit, old version and draft restoration fit $size',
      (tester) async {
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1;
        tester.view.viewInsets = FakeViewPadding(
          bottom: size.width < 900 ? 160 : 0,
        );
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
          tester.view.resetViewInsets();
        });
        final store = ReaderStore.forTest(NativeDatabase.memory());
        final notes = IdeaRepository(store);
        final book = await store.addBook('银狐', '/synthetic.txt');
        final run = await seedSummary(notes, book);
        try {
          await tester.pumpWidget(
            MaterialApp(
              home: Builder(
                builder: (context) => Scaffold(
                  body: TextButton(
                    onPressed: () => Navigator.push<void>(
                      context,
                      MaterialPageRoute(
                        builder: (_) =>
                            SummaryEditorPage(repository: notes, run: run),
                      ),
                    ),
                    child: const Text('打开整理'),
                  ),
                ),
              ),
            ),
          );
          await tester.tap(find.text('打开整理'));
          await settleDatabase(tester);
          final body = find.byKey(const ValueKey('summary-edit-body'));
          expect(tester.widget<TextField>(body).controller!.text, 'AI 原稿');
          await tester.enterText(body, '人工整理第一稿');
          FocusManager.instance.primaryFocus?.unfocus();
          final save = find.widgetWithText(FilledButton, '保存整理版本');
          await revealControl(tester, save);
          await tester.tap(save);
          await settleDatabase(tester);
          await tester.runAsync(() async {
            expect((await store.latestSummaryEdit(run.id))!.body, '人工整理第一稿');
            expect((await notes.run(run.id))!.content, 'AI 原稿');
          });
          await revealControl(tester, body, delta: -100);
          await tester.enterText(body, '尚未完成的草稿');
          FocusManager.instance.primaryFocus?.unfocus();
          tester.binding.handleAppLifecycleStateChanged(
            AppLifecycleState.inactive,
          );
          await settleDatabase(tester);
          tester.binding.handleAppLifecycleStateChanged(
            AppLifecycleState.resumed,
          );
          await tester.pageBack();
          await settleDatabase(tester);
          expect(find.text('打开整理'), findsOneWidget);
          await tester.tap(find.text('打开整理'));
          await settleDatabase(tester);
          expect(tester.widget<TextField>(body).controller!.text, '尚未完成的草稿');
          expect(find.text('已恢复未保存的整理草稿'), findsOneWidget);
          final load = find.widgetWithText(TextButton, '载入');
          await revealControl(tester, load);
          await tester.tap(load);
          await settleDatabase(tester);
          await revealControl(tester, body, delta: -100);
          expect(tester.widget<TextField>(body).controller!.text, '人工整理第一稿');
          await tester.enterText(body, '');
          FocusManager.instance.primaryFocus?.unfocus();
          await tester.pageBack();
          await settleDatabase(tester);
          await tester.tap(find.text('打开整理'));
          await settleDatabase(tester);
          expect(tester.widget<TextField>(body).controller!.text, '');
          expect(tester.takeException(), isNull);
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          await settleDatabase(tester);
          await closeTestStore(tester, store);
        }
      },
      variant: TargetPlatformVariant({
        TargetPlatform.windows,
        TargetPlatform.android,
      }),
    );
  }
}
