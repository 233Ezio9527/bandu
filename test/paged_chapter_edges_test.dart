import 'dart:io';

import 'package:bandu_reader/core/epub_source.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/reader_experience.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/shelf_repository.dart';
import 'package:bandu_reader/main.dart';
import 'package:bandu_reader/ui/epub_surface.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'helpers/real_ui_wait.dart';

void main() {
  testWidgets(
    'paged first and last screens turn real chapters without granting skipped reading',
    (tester) async {
      final root = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('bandu-paged-edges-'),
      ))!;
      final store = ReaderStore.forTest(NativeDatabase.memory()),
          shelf = ShelfRepository(store, root);
      const first = '第一章 狐狸\n\n狐狸来到河边。\n\n', second = '第二章 地图\n\n朋友找到地图。\n\n';
      final id = (await tester.runAsync(() async {
        final id = await store.addBook('分页章节边界', '${root.path}/source.txt');
        await store.addBlocks(id, [const TextBlock(0, 0, first + second)]);
        await store.addChapters(id, [
          const ChapterEntry('第一章 狐狸', '', 0, first.length),
          const ChapterEntry(
            '第二章 地图',
            '',
            first.length,
            first.length + second.length,
          ),
        ]);
        await store.setState(id, 'ready');
        await shelf.saveExperience(
          id,
          const ReaderExperience(readingMode: 'paged'),
        );
        return id;
      }))!;
      bool ready(String key) =>
          find.byKey(ValueKey(key)).evaluate().isNotEmpty &&
          tester.widget<IconButton>(find.byKey(ValueKey(key))).onPressed !=
              null;
      try {
        await tester.pumpWidget(
          BanduApp(
            store: store,
            library: root,
            container: root,
            requestFactory: () => throw StateError('Offline test'),
          ),
        );
        await waitForRealUi(
          tester,
          () => find.byKey(ValueKey('shelf-open-$id')).evaluate().isNotEmpty,
        );
        await tester.tap(find.byKey(ValueKey('shelf-open-$id')));
        await waitForRealUi(tester, () => ready('reader-page-next'));
        expect(ready('reader-page-prev'), false);
        expect(
          tester
              .widget<IconButton>(
                find.byKey(const ValueKey('reader-page-next')),
              )
              .tooltip,
          '下一章',
        );
        await tester.tap(find.byKey(const ValueKey('reader-page-next')));
        await waitForRealUi(
          tester,
          () =>
              ready('reader-page-prev') &&
              tester
                  .widgetList<EpubSurface>(find.byType(EpubSurface))
                  .every((s) => s.window.start >= first.length),
        );
        expect(ready('reader-page-next'), false);
        expect(
          tester
              .widget<IconButton>(
                find.byKey(const ValueKey('reader-page-prev')),
              )
              .tooltip,
          '上一章',
        );
        await tester.tap(find.byKey(const ValueKey('reader-page-prev')));
        await waitForRealUi(
          tester,
          () =>
              ready('reader-page-next') &&
              tester
                  .widgetList<EpubSurface>(find.byType(EpubSurface))
                  .every((s) => s.window.start < first.length),
        );
        expect((await tester.runAsync(() => store.usageTotals()))!.attempts, 0);
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.runAsync(store.close);
        await tester.runAsync(() async {
          if (!root.absolute.path.contains('bandu-paged-edges-')) {
            throw StateError('Unexpected fixture');
          }
          await root.delete(recursive: true);
        });
      }
    },
  );
}
