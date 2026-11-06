import 'package:bandu_reader/core/epub_source.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/ui/chapter_editor_page.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'helpers/real_ui_wait.dart';

void main() {
  testWidgets('hidden chapter rename does not prefill an unread title', (
    tester,
  ) async {
    final store = ReaderStore.forTest(NativeDatabase.memory());
    late BookEntry book;
    await tester.runAsync(() async {
      final id = await store.addBook('隐藏标题', '/synthetic.txt');
      await store.addBlocks(id, [const TextBlock(0, 0, '正文')]);
      await store.addChapters(id, [const ChapterEntry('未读秘密标题', '', 0, 2)]);
      await store.setState(id, 'ready');
      book = (await store.books()).single;
    });
    try {
      await tester.pumpWidget(
        MaterialApp(
          home: ChapterEditorPage(
            store: store,
            book: book,
            splitOffset: 0,
            hideUnreadTitles: true,
          ),
        ),
      );
      await waitForRealUi(
        tester,
        () => find.text('未读章节').evaluate().isNotEmpty,
      );
      expect(find.text('未读秘密标题'), findsNothing);
      await tester.tap(find.byTooltip('编辑第 1 节'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('修改标题'));
      await tester.pumpAndSettle();
      expect(find.byType(TextField), findsNothing);
      expect(find.text('未读秘密标题'), findsNothing);
      expect(find.textContaining('本章标题已隐藏'), findsOneWidget);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
      await tester.runAsync(store.close);
    }
  });
  for (final size in [
    const Size(393, 852),
    const Size(852, 393),
    const Size(800, 1280),
    const Size(1280, 800),
  ]) {
    testWidgets('chapter edit and undo fit $size and preserve source', (
      tester,
    ) async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final store = ReaderStore.forTest(NativeDatabase.memory());
      late BookEntry book;
      await tester.runAsync(() async {
        final id = await store.addBook('本地目录', '/owned-synthetic.txt');
        await store.addBlocks(id, [const TextBlock(0, 0, '甲乙丙丁戊己庚辛')]);
        await store.addChapters(id, [const ChapterEntry('第一章', '', 0, 8)]);
        await store.setState(id, 'ready');
        book = (await store.books()).single;
      });
      try {
        await tester.pumpWidget(
          MaterialApp(
            home: ChapterEditorPage(store: store, book: book, splitOffset: 4),
          ),
        );
        await waitForRealUi(
          tester,
          () => find.text('第一章').evaluate().isNotEmpty,
        );
        await tester.tap(find.byTooltip('编辑第 1 节'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('在选定位置拆分'));
        if (size.height < 500) {
          tester.view.viewInsets = const FakeViewPadding(bottom: 160);
          addTearDown(tester.view.resetViewInsets);
        }
        await tester.pumpAndSettle();
        await tester.enterText(find.byType(TextField), '第二章');
        await tester.tap(find.text('保存'));
        tester.view.resetViewInsets();
        await waitForRealUi(
          tester,
          () => find.text('第二章').evaluate().isNotEmpty,
        );
        await tester.tap(find.byTooltip('编辑第 2 节'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('修改标题'));
        await tester.pumpAndSettle();
        await tester.enterText(find.byType(TextField), '河边');
        await tester.tap(find.text('保存'));
        await waitForRealUi(
          tester,
          () => find.text('河边').evaluate().isNotEmpty,
        );
        await tester.tap(find.byTooltip('编辑第 1 节'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('与下一章合并'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('确认'));
        await waitForRealUi(
          tester,
          () =>
              find.text('河边').evaluate().isEmpty &&
              find.byType(LinearProgressIndicator).evaluate().isEmpty,
        );
        await tester.tap(find.text('撤销上次'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('确认'));
        await waitForRealUi(
          tester,
          () => find.text('河边').evaluate().isNotEmpty,
        );
        expect(
          (await tester.runAsync(
            () => store.selection(book.id, 0, book.units),
          ))!.text,
          '甲乙丙丁戊己庚辛',
        );
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
        await tester.runAsync(store.close);
      }
    });
  }
}
