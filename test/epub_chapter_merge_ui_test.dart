import 'package:bandu_reader/core/epub_source.dart';
import 'package:bandu_reader/core/epub_presentation.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/ui/chapter_editor_page.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'helpers/real_ui_wait.dart';

void main() {
  for (final size in [
    const Size(393, 852),
    const Size(852, 393),
    const Size(800, 1280),
    const Size(1280, 800),
  ]) {
    testWidgets(
      'EOF image merge and undo fit $size',
      (tester) async {
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        final store = ReaderStore.forTest(NativeDatabase.memory());
        late BookEntry book;
        await tester.runAsync(() async {
          final id = await store.addBook('合成图片尾页', '/owned.epub');
          await store.addBlocks(id, [const TextBlock(0, 0, '甲')]);
          await store.addPresentation(id, [
            const EpubRun(
              1,
              1,
              EpubStyle(),
              image: 'a.png',
              document: 'a.xhtml',
            ),
            const EpubRun(
              1,
              1,
              EpubStyle(),
              image: 'b.png',
              document: 'b.xhtml',
            ),
          ]);
          await store.addChapters(id, [
            const ChapterEntry('正文', 'text.xhtml', 0, 1),
            const ChapterEntry('封底正面', 'a.xhtml', 1, 1),
            const ChapterEntry('封底反面', 'b.xhtml', 1, 1),
          ]);
          await store.finishPresentation(id);
          await store.setState(id, 'ready');
          book = (await store.books()).single;
        });
        try {
          await tester.pumpWidget(
            MaterialApp(
              home: ChapterEditorPage(store: store, book: book, splitOffset: 1),
            ),
          );
          await waitForRealUi(
            tester,
            () => find.text('封底反面').evaluate().isNotEmpty,
          );
          await tester.tap(find.byTooltip('编辑第 2 节'));
          await tester.pumpAndSettle();
          await tester.tap(find.text('与下一章合并'));
          await tester.pumpAndSettle();
          await tester.tap(find.text('确认'));
          await waitForRealUi(
            tester,
            () =>
                find.text('封底反面').evaluate().isEmpty &&
                find.byType(LinearProgressIndicator).evaluate().isEmpty,
          );
          expect(
            await tester.runAsync(() async {
              final chapter = (await store.chapters(book.id)).last;
              return (await store.chapterWindow(
                book.id,
                0,
                chapter,
              )).presentation.where((r) => r.image != null).length;
            }),
            2,
          );
          await tester.tap(find.text('撤销上次'));
          await tester.pumpAndSettle();
          await tester.tap(find.text('确认'));
          await waitForRealUi(
            tester,
            () => find.text('封底反面').evaluate().isNotEmpty,
          );
          expect(tester.takeException(), isNull);
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pumpAndSettle();
          await tester.runAsync(store.close);
        }
      },
      variant: TargetPlatformVariant({
        TargetPlatform.windows,
        TargetPlatform.android,
      }),
    );
  }
}
