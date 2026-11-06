import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/ideas/repository.dart';
import 'package:bandu_reader/ui/idea_editor.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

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
    testWidgets('idea editor retains old version and fits keyboard at $size', (
      tester,
    ) async {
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
      final notes = IdeaRepository(store),
          book = await store.addBook('银狐', '/synthetic.txt');
      final note = await notes.add(book, '未修改的原始点子', ['动物'], title: '旧标题');
      try {
        await tester.pumpWidget(
          MaterialApp(
            home: Builder(
              builder: (context) => Scaffold(
                body: TextButton(
                  onPressed: () => Navigator.push<bool>(
                    context,
                    MaterialPageRoute(
                      builder: (_) =>
                          IdeaEditorPage(repository: notes, idea: note),
                    ),
                  ),
                  child: const Text('编辑'),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('编辑'));
        await settleDatabase(tester);
        await tester.enterText(
          find.byKey(const ValueKey('edit-idea-title')),
          '新标题',
        );
        await tester.ensureVisible(
          find.byKey(const ValueKey('edit-idea-body')),
        );
        await tester.enterText(
          find.byKey(const ValueKey('edit-idea-body')),
          '根据新线索修改的猜想',
        );
        FocusManager.instance.primaryFocus?.unfocus();
        await tester.pumpAndSettle();
        final save = find.widgetWithText(FilledButton, '保存修改');
        await revealControl(tester, save);
        await tester.tap(save);
        await settleDatabase(tester);
        expect(find.text('编辑'), findsOneWidget);
        expect(tester.takeException(), isNull);
        await tester.runAsync(() async {
          final updated = (await notes.byId(note.id))!;
          expect(updated.title, '新标题');
          expect(updated.body, '根据新线索修改的猜想');
          expect((await notes.revisions(note.id)).single['body'], '未修改的原始点子');
          expect((await store.usageTotals()).attempts, 0);
        });
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
        await closeTestStore(tester, store);
      }
    });
  }
}
