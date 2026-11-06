import 'dart:io';

import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/book_storage.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/shelf_repository.dart';
import 'package:bandu_reader/ui/book_storage_page.dart';
import 'package:bandu_reader/ui/font_library_page.dart';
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
        'storage detail previews and clears only caches at $size / $platform',
        (tester) async {
          await tester.binding.setSurfaceSize(size);
          addTearDown(() => tester.binding.setSurfaceSize(null));
          final parent = Directory('D:/codex-toolchains/temp/bandu');
          final root = (await tester.runAsync(() async {
            await parent.create(recursive: true);
            return parent.createTemp('storage-ui-v042-');
          }))!;
          final store = ReaderStore.forTest(NativeDatabase.memory());
          late int id;
          late File source, cached;
          await tester.runAsync(() async {
            source = File('${root.path}/originals/test.txt');
            await source.parent.create(recursive: true);
            await source.writeAsString('银狐等候。');
            id = await store.addBook('存储测试书', source.path);
            await store.addBlocks(id, [const TextBlock(0, 0, '银狐等候。')]);
            await store.setState(id, 'ready');
            cached = File(
              '${root.path}/originals/.bandu-epub-cache/test.txt/cover.png',
            );
            await cached.parent.create(recursive: true);
            await cached.writeAsBytes([1, 2, 3]);
          });
          try {
            await tester.pumpWidget(
              MaterialApp(
                theme: ThemeData(platform: platform),
                home: BookStorageDetailPage(
                  storage: BookStorage(store, root),
                  bookId: id,
                ),
              ),
            );
            await waitForRealUi(
              tester,
              () =>
                  find.text('存储测试书').evaluate().isNotEmpty &&
                  find.byType(LinearProgressIndicator).evaluate().isEmpty,
            );
            expect(tester.takeException(), isNull);
            final clean = find.text('预览图片缓存清理');
            bool canClean() {
              final ancestors = find
                  .ancestor(
                    of: clean,
                    matching: find.byWidgetPredicate((w) => w is FilledButton),
                  )
                  .evaluate();
              return ancestors.isNotEmpty &&
                  (ancestors.first.widget as FilledButton).onPressed != null;
            }

            await revealControl(tester, clean);
            await tester.tap(clean);
            await waitForRealUi(
              tester,
              () => find.text('清理可重新生成的图片缓存？').evaluate().isNotEmpty,
            );
            await tester.pump(const Duration(milliseconds: 350));
            expect(await tester.runAsync(cached.exists), true);
            await tester.tap(find.text('取消'));
            await waitForRealUi(
              tester,
              () => find.byType(AlertDialog).evaluate().isEmpty && canClean(),
            );
            expect(await tester.runAsync(cached.exists), true);
            await revealControl(tester, clean);
            await tester.tap(clean);
            await waitForRealUi(
              tester,
              () => find.text('确认清理缓存').evaluate().isNotEmpty,
            );
            await tester.pump(const Duration(milliseconds: 350));
            await tester.tap(find.text('确认清理缓存'));
            await waitForRealUi(
              tester,
              () =>
                  find
                      .byKey(const ValueKey('book-storage-message'))
                      .evaluate()
                      .isNotEmpty &&
                  tester
                          .widget<SelectableText>(
                            find.byKey(const ValueKey('book-storage-message')),
                          )
                          .data ==
                      '已清理 3 B 图片缓存' &&
                  find.byType(LinearProgressIndicator).evaluate().isEmpty,
            );
            expect(await tester.runAsync(cached.exists), false);
            expect(await tester.runAsync(source.readAsString), '银狐等候。');
            expect(tester.takeException(), isNull);
          } finally {
            await tester.pumpWidget(const SizedBox());
            await tester.runAsync(store.close);
            await tester.runAsync(() => root.delete(recursive: true));
          }
        },
        variant: TargetPlatformVariant.only(platform),
      );
    }
  }
  testWidgets('book list paging, search and recycled view stay bounded', (
    tester,
  ) async {
    final store = ReaderStore.forTest(NativeDatabase.memory());
    final root = Directory(
      'D:/codex-toolchains/temp/bandu/unused-storage-ui-root',
    );
    for (var i = 0; i < 26; i++) {
      final id = await store.addBook('样本 $i', '${root.path}/$i.txt');
      await store.setState(id, 'ready');
    }
    final last = (await store.books()).last;
    await ShelfRepository(store, root).trash(last.id, true);
    try {
      await tester.pumpWidget(
        MaterialApp(
          home: BookStoragePage(store: store, root: root),
        ),
      );
      await waitForRealUi(
        tester,
        () =>
            find.text('第 1 页 · 共 25 本').evaluate().isNotEmpty &&
            find.byType(LinearProgressIndicator).evaluate().isEmpty,
      );
      await tester.tap(find.byTooltip('下一页书籍'));
      await waitForRealUi(
        tester,
        () =>
            find.text('第 2 页 · 共 25 本').evaluate().isNotEmpty &&
            find.byType(LinearProgressIndicator).evaluate().isEmpty,
      );
      await tester.tap(find.byType(Switch));
      await waitForRealUi(
        tester,
        () =>
            find.text('第 1 页 · 共 1 本').evaluate().isNotEmpty &&
            find.byType(LinearProgressIndicator).evaluate().isEmpty,
      );
      expect(find.text(last.title), findsOneWidget);
    } finally {
      await tester.pumpWidget(const SizedBox());
      await store.close();
    }
  });
  testWidgets(
    'font metadata manager removes unused files and rejects referenced fonts without native loading',
    (tester) async {
      final store = ReaderStore.forTest(NativeDatabase.memory());
      final bytes = (await tester.runAsync(
        () => File('assets/fonts/BanduReportSC-Regular.ttf').readAsBytes(),
      ))!;
      final entry = await store.importLocalFont('合成字体', bytes);
      final id = await store.addBook('字体书', '/fixture.txt');
      await store.customStatement('INSERT INTO reading_options VALUES(?,?)', [
        id,
        '{"font":"${entry.id}"}',
      ]);
      try {
        await tester.pumpWidget(
          MaterialApp(home: FontLibraryPage(store: store)),
        );
        await waitForRealUi(
          tester,
          () => find.text('合成字体').evaluate().isNotEmpty,
        );
        await tester.tap(find.byTooltip('移除 合成字体'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('移除字体'));
        await waitForRealUi(
          tester,
          () => find.text('仍有书籍或模板使用此字体，请先改用其他字体').evaluate().isNotEmpty,
        );
        expect((await store.localFonts()).length, 1);
        await store.customStatement(
          'DELETE FROM reading_options WHERE book_id=?',
          [id],
        );
        await tester.tap(find.byTooltip('移除 合成字体'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('移除字体'));
        await waitForRealUi(
          tester,
          () =>
              find.text('字体文件已移除；其他书籍及模板保持原设置').evaluate().isNotEmpty &&
              find.byType(LinearProgressIndicator).evaluate().isEmpty,
        );
        expect(await store.localFonts(), isEmpty);
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox());
        await store.close();
      }
    },
  );
}
