import 'dart:io';

import 'package:bandu_reader/core/comic_source.dart';
import 'package:bandu_reader/data/comic_options.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/shelf_repository.dart';
import 'package:bandu_reader/main.dart';
import 'package:bandu_reader/ui/comic_images.dart';
import 'package:bandu_reader/ui/comic_surface.dart';
import 'package:bandu_reader/ui/reader_workspace.dart';
import 'package:bandu_reader/ui/idea_library.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'reading_workflow_test.dart' show settleDatabase, closeTestStore;

void main() {
  final finishedStores = <ReaderStore>{};
  Future<void> finish(
    WidgetTester tester,
    ReaderStore store,
    Directory root,
  ) async {
    if (!finishedStores.add(store)) return;
    await tester.pumpWidget(const SizedBox.shrink());
    var imagesDone = false;
    final pending = waitForComicImages().then((_) => imagesDone = true);
    for (var i = 0; i < 200 && !imagesDone; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump(const Duration(milliseconds: 10));
    }
    expect(imagesDone, true, reason: '图片任务关闭未完成');
    await pending;
    await closeTestStore(tester, store);
    await tester.runAsync(() => root.delete(recursive: true));
  }

  Future<int> prepare(
    WidgetTester tester,
    ReaderStore store,
    Directory originals,
    String title,
  ) async {
    debugPrint('comic fixture: copying');
    final file = await tester.runAsync(
      () =>
          File('test/fixtures/comics/natural.cbz')
              .copy('${originals.path}/comic.cbz'),
    );
    final pages = await tester.runAsync(() => indexComicArchive(file!.path));
    debugPrint('comic fixture: indexed');
    final id = await store.addBook(title, file!.path, kind: 'comic');
    await store.saveComicIndex(id, pages!, path: file.path);
    return id;
  }

  testWidgets(
    'Windows comic pages, settings, source position and idea entry work without image AI',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1200, 800));
      debugPrint('comic desktop: sized');
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final root = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('bandu-comic-ui-'),
      ))!;
      final originals = (await tester.runAsync(
        () => Directory('${root.path}/originals').create(),
      ))!;
      debugPrint('comic desktop: directory');
      final store = ReaderStore.forTest(NativeDatabase.memory());
      addTearDown(() => finish(tester, store, root));
      final id = await prepare(tester, store, originals, '漫画界面');
      debugPrint('comic desktop: fixture ready');
      final repo = ShelfRepository(store, root);
      await tester.pumpWidget(BanduApp(store: store, library: originals));
      await settleDatabase(tester);
      await tester.tap(find.text('漫画界面'));
      await settleDatabase(tester);
      expect(find.byType(ComicSurface), findsOneWidget);
      expect(find.byKey(const ValueKey('comic-image-0')), findsOneWidget);
      expect(find.text('解释当前内容'), findsNothing);
      expect(find.byTooltip('下一页'), findsOneWidget);
      final workspace = tester.widget<ReaderWorkspace>(
        find.byType(ReaderWorkspace),
      );
      final nextRect = tester.getRect(find.byTooltip('下一页'));
      final toolbarRect = tester.getRect(find.byKey(workspace.toolbarKey!));
      expect(
        nextRect.overlaps(toolbarRect),
        false,
        reason: 'The floating toolbar must use the existing comic padding, not cover page navigation',
      );
      expect(find.byTooltip('下一页').hitTestable(), findsOneWidget);
      await tester.tap(find.byTooltip('下一页'));
      await settleDatabase(tester);
      expect(find.byKey(const ValueKey('comic-image-1')), findsOneWidget);
      await tester.tap(find.byTooltip('漫画阅读设置'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('横屏双页'));
      await tester.tap(find.text('保存'));
      await settleDatabase(tester);
      expect(find.byKey(const ValueKey('comic-image-1')), findsOneWidget);
      expect(find.byKey(const ValueKey('comic-image-2')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('book-ideas')));
      await settleDatabase(tester);
      expect(find.byType(IdeaComposePage), findsOneWidget);
      expect(find.text('仅保存'), findsOneWidget);
      Navigator.of(tester.element(find.byType(IdeaComposePage))).pop();
      await settleDatabase(tester);
      await tester.tap(find.byTooltip('返回书架'));
      await settleDatabase(tester);
      final position = await tester.runAsync(() => repo.comicPosition(id, 3));
      expect(position!.page, 1);
      await tester.tap(find.text('漫画界面'));
      await settleDatabase(tester);
      expect(find.byKey(const ValueKey('comic-image-1')), findsOneWidget);
      expect(find.byKey(const ValueKey('comic-image-2')), findsOneWidget);
      expect(tester.takeException(), null);
      await finish(tester, store, root);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.windows),
  );

  testWidgets(
    'Android portrait scroll is continuous, restores an in-page anchor and has no page-turn buttons',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(390, 780));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final root = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('bandu-comic-mobile-'),
      ))!;
      final originals = (await tester.runAsync(
        () => Directory('${root.path}/originals').create(),
      ))!;
      final store = ReaderStore.forTest(NativeDatabase.memory());
      addTearDown(() => finish(tester, store, root));
      final id = await prepare(tester, store, originals, '手机漫画');
      debugPrint('comic mobile: fixture ready');
      final repo = ShelfRepository(store, root);
      await repo.saveComicPosition(id, const ComicPosition(1, fraction: .3));
      await tester.pumpWidget(BanduApp(store: store, library: originals));
      await settleDatabase(tester);
      await tester.tap(find.text('手机漫画'));
      await settleDatabase(tester);
      expect(find.byKey(const ValueKey('comic-scroll')), findsOneWidget);
      expect(find.byTooltip('下一页'), findsNothing);
      expect(find.byTooltip('上一页'), findsNothing);
      expect(find.text('2 / 3 页'), findsOneWidget);
      final image = find.byKey(const ValueKey('comic-image-1'));
      final point = tester.getTopLeft(image) + const Offset(100, 200);
      await tester.tapAt(point);
      await tester.pump(const Duration(milliseconds: 80));
      await tester.tapAt(point);
      await settleDatabase(tester);
      expect(find.byKey(const ValueKey('comic-zoom-dialog')), findsOneWidget);
      expect(find.byKey(const ValueKey('comic-zoom-image')), findsOneWidget);
      await tester.tap(find.byTooltip('关闭放大'));
      await settleDatabase(tester);
      await tester.drag(
        find.byKey(const ValueKey('comic-scroll')),
        const Offset(0, -450),
      );
      await settleDatabase(tester);
      await tester.tap(find.byTooltip('返回书架'));
      await settleDatabase(tester);
      final saved = await tester.runAsync(() => repo.comicPosition(id, 3));
      expect(saved!.page, greaterThanOrEqualTo(1));
      await tester.tap(find.text('手机漫画'));
      await settleDatabase(tester);
      final restored = await tester.runAsync(() => repo.comicPosition(id, 3));
      expect(restored!.page, saved.page);
      expect(restored.fraction, closeTo(saved.fraction, .02));
      expect(tester.takeException(), null);
      await finish(tester, store, root);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );
}
