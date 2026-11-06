import 'dart:io';

import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/main.dart';
import 'package:bandu_reader/ui/epub_surface.dart';
import 'package:bandu_reader/ui/text_search_page.dart';
import 'package:bandu_reader/ui/chapter_rules_page.dart';
import 'package:bandu_reader/ui/analysis_page.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'reading_workflow_test.dart' show settleDatabase;

void main() {
  testWidgets(
    'reader More menu opens real text search and chapter-rule pages without requiring an error banner',
    (tester) async {
      final store = ReaderStore.forTest(NativeDatabase.memory());
      final book = await store.addBook('工具入口', 'source.txt');
      await store.addBlocks(book, [
        const TextBlock(0, 0, '卷一 石桥\n银狐走近石桥。\n卷二 林间\n旅人读信。'),
      ]);
      await store.setState(book, 'ready');
      await tester.pumpWidget(
        BanduApp(store: store, library: Directory.systemTemp),
      );
      await settleDatabase(tester);
      await tester.tap(find.text('工具入口'));
      for (
        var i = 0;
        i < 10 && find.byType(EpubSurface).evaluate().isEmpty;
        i++
      ) {
        await settleDatabase(tester);
      }
      expect(find.byType(MaterialBanner), findsNothing);
      await tester.tap(find.byTooltip('更多'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('本书文本查找'));
      await tester.pumpAndSettle();
      expect(find.byType(TextSearchView), findsOneWidget);
      await tester.enterText(
        find.byKey(const ValueKey('book-search-query')),
        '银狐',
      );
      await tester.tap(find.text('查找'));
      await settleDatabase(tester);
      expect(find.textContaining('原文位置 ['), findsOneWidget);
      await tester.pageBack();
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('更多'));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('本书小说解析'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('本书小说解析'));
      await settleDatabase(tester);
      expect(find.byType(AnalysisPage), findsOneWidget);
      expect((await store.usageTotals()).attempts, 0);
      await tester.pageBack();
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('更多'));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('本书章节规则'));
      await tester.pumpAndSettle();
      expect(find.text('本书章节规则').hitTestable(), findsOneWidget);
      await tester.tap(find.text('本书章节规则'));
      await settleDatabase(tester);
      expect(find.byType(ChapterRulesPage), findsOneWidget);
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(find.byType(MaterialBanner), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
      await store.close();
    },
  );
}
