import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/ideas/repository.dart';
import 'package:bandu_reader/ideas/session.dart';
import 'package:bandu_reader/ui/idea_library.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'ai_repository_test.dart' show MemoryVault;
import 'reading_workflow_test.dart' show closeTestStore, settleDatabase;
import 'helpers/reveal_control.dart';

void main() {
  WidgetController.hitTestWarningShouldBeFatal = true;
  for (final size in [const Size(393, 852), const Size(852, 393)]) {
    testWidgets(
      'favorite, edit, delete and restore remain local at $size',
      (tester) async {
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });
        final store = ReaderStore.forTest(NativeDatabase.memory());
        final repository = IdeaRepository(store),
            book = await store.addBook('银狐', '/synthetic.txt');
        final note = await repository.add(book, '保留这条原始想法', [], title: '初始标题');
        final session = IdeaSession(
          repository,
          AiRepository(store),
          MemoryVault(),
          checkSource: (_, _) async {},
          scopeRevision: () => 0,
          available: () => true,
          requestFactory: () =>
              throw StateError('Local management must not call AI'),
        );
        try {
          await tester.pumpWidget(
            MaterialApp(
              home: IdeaLibraryPage(
                repository: repository,
                session: session,
                bookId: book,
                bookTitle: '银狐',
                onOpen: (_) async {},
              ),
            ),
          );
          await settleDatabase(tester);
          Future<void> menu(String action) async {
            await tester.tap(find.byTooltip('管理点子'));
            await tester.pumpAndSettle();
            await tester.tap(find.text(action).last);
            await settleDatabase(tester);
          }

          Future<void> filter(String label) async {
            await tester.tap(find.byTooltip('筛选点子'));
            await tester.pumpAndSettle();
            await tester.tap(
              find.widgetWithText(CheckedPopupMenuItem<String>, label),
            );
            await settleDatabase(tester);
          }

          await menu('收藏');
          await filter('仅收藏');
          expect(find.text('初始标题'), findsOneWidget);
          await menu('编辑点子');
          await tester.enterText(
            find.byKey(const ValueKey('edit-idea-title')),
            '改过的标题',
          );
          FocusManager.instance.primaryFocus?.unfocus();
          await tester.pumpAndSettle();
          final save = find.widgetWithText(FilledButton, '保存修改');
          await revealControl(tester, save);
          await tester.tap(save);
          await settleDatabase(tester);
          expect(find.text('改过的标题'), findsOneWidget);
          await menu('删除点子');
          await tester.tap(find.widgetWithText(FilledButton, '删除'));
          await settleDatabase(tester);
          expect(find.text('改过的标题'), findsNothing);
          await filter('已删除');
          expect(find.text('改过的标题'), findsOneWidget);
          await menu('恢复点子');
          expect(find.text('改过的标题'), findsNothing);
          await filter('全部点子');
          expect(find.text('改过的标题'), findsOneWidget);
          await tester.runAsync(() async {
            expect((await repository.byId(note.id))!.favorite, true);
            expect(
              (await repository.revisions(note.id)).single['title'],
              '初始标题',
            );
            expect((await store.usageTotals()).attempts, 0);
          });
          expect(tester.takeException(), isNull);
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pumpAndSettle();
          session.dispose();
          await closeTestStore(tester, store);
        }
      },
      variant: const TargetPlatformVariant({
        TargetPlatform.windows,
        TargetPlatform.android,
      }),
    );
  }
}
