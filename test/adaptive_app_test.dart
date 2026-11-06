import 'dart:io';

import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/main.dart';
import 'package:flutter/material.dart';
import 'package:bandu_reader/ui/epub_surface.dart';
import 'package:bandu_reader/ui/idea_library.dart';
import 'package:bandu_reader/ui/library_maintenance.dart';
import 'package:flutter_test/flutter_test.dart';

import 'reading_workflow_test.dart' show settleDatabase, closeTestStore;
import 'helpers/real_ui_wait.dart';

void main() {
  for (final size in [
    const Size(393, 852),
    const Size(852, 393),
    const Size(800, 1280),
    const Size(1280, 800),
  ]) {
    testWidgets('shelf and reader fit $size without overflow', (tester) async {
      await tester.binding.setSurfaceSize(size);
      addTearDown(() => tester.binding.setSurfaceSize(null));
      late Directory temp;
      late ReaderStore store;
      await tester.runAsync(() async {
        temp = await Directory.systemTemp.createTemp('bandu-ui-');
        store = ReaderStore(File('${temp.path}/reader.sqlite'));
        final id = await store.addBook('界面测试小说', '${temp.path}/original.txt');
        await store.addBlocks(id, [const TextBlock(0, 0, '第一段内容。\n第二段内容。\n')]);
        await store.setState(id, 'ready');
      });
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await closeTestStore(tester, store);
        await tester.runAsync(() async {
          if (await temp.exists()) await temp.delete(recursive: true);
        });
      });
      await tester.pumpWidget(
        BanduApp(store: store, library: Directory('${temp.path}/originals')),
      );
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 200)),
      );
      await settleDatabase(tester);
      expect(tester.takeException(), isNull);
      expect(find.text('界面测试小说'), findsOneWidget);
      await tester.ensureVisible(find.text('界面测试小说'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('界面测试小说'));
      await waitForRealUi(
        tester,
        () => find.byType(EpubSurface).evaluate().isNotEmpty,
        reason: 'Reader did not finish loading after opening the shelf book',
      );
      expect(find.byType(EpubSurface), findsOneWidget);
      await tester.pumpAndSettle();
      expect(find.byType(EpubSurface), findsOneWidget);
      expect(find.text('欸☝️🤓'), findsNWidgets(2));
      expect(find.byTooltip('跨书灵感总览'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('book-ideas')));
      await tester.pumpAndSettle();
      expect(find.byType(IdeaComposePage), findsOneWidget);
      expect(find.byKey(const ValueKey('idea-body')), findsOneWidget);
      expect(find.byType(IdeaLibraryPage), findsNothing);
      await tester.tap(find.byTooltip('本书点子库'));
      for (
        var i = 0;
        i < 40 && find.byType(CircularProgressIndicator).evaluate().isNotEmpty;
        i++
      ) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)),
        );
        await tester.pump();
      }
      await settleDatabase(tester);
      expect(find.byType(IdeaLibraryPage), findsOneWidget);
      await tester.pageBack();
      await tester.pumpAndSettle();
      await tester.pageBack();
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('更多'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('存储与备份'));
      await tester.pumpAndSettle();
      await waitForRealUi(
        tester,
        () => find.byType(LibraryMaintenancePage).evaluate().isNotEmpty,
        reason: 'Storage navigation did not finish',
      );
      await settleDatabase(tester);
      expect(find.byType(LibraryMaintenancePage), findsOneWidget);
      expect(find.text('本机书库占用'), findsOneWidget);
      await tester.scrollUntilVisible(
        find.text('导出 JSON'),
        150,
        scrollable: find.byType(Scrollable).last,
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });
  }
}
