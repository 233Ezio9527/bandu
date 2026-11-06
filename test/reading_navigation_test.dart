import 'dart:io';

import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/core/read_scope.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/main.dart';
import 'package:bandu_reader/ui/reading_history_page.dart';
import 'package:bandu_reader/ui/epub_surface.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'reading_workflow_test.dart' show settleDatabase;

void main() {
  testWidgets(
    'a directory limit leaves source readable and chapter settings accessible',
    (tester) async {
      final store = ReaderStore.forTest(NativeDatabase.memory());
      try {
        final assembler = BlockAssembler();
        final raw = '第一章\n' * 20001;
        final book = await store.addBook('目录超限仍可读', '/many.txt');
        await store.addBlocks(book, [
          ...assembler.add(raw),
          ...assembler.finish(),
        ]);
        await store.setState(book, 'ready');
        await tester.pumpWidget(
          BanduApp(store: store, library: Directory.systemTemp),
        );
        await settleDatabase(tester);
        await tester.ensureVisible(find.text('目录超限仍可读'));
        await tester.tap(find.text('目录超限仍可读'));
        await settleDatabase(tester);
        expect(find.byType(EpubSurface), findsWidgets);
        expect(find.textContaining('本地目录未生成'), findsOneWidget);
        expect(find.text('这本书没有可阅读的正文'), findsNothing);
        expect(await store.chapters(book), isEmpty);
        expect((await store.selection(book, 0, 4)).text, raw.substring(0, 4));
        await tester.tap(find.byTooltip('更多'));
        await tester.pumpAndSettle();
        expect(find.text('本书章节规则'), findsOneWidget);
        await tester.ensureVisible(find.text('本书章节规则'));
        await tester.pumpAndSettle();
        expect(find.text('本书章节规则').hitTestable(), findsOneWidget);
        await tester.tap(find.text('本书章节规则'));
        await settleDatabase(tester);
        expect(find.byKey(const ValueKey('chapter-pattern')), findsOneWidget);
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await store.close();
      }
    },
  );
  testWidgets(
    'real reader progress and history jumps preserve unread gaps and return to a previous location',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final store = ReaderStore.forTest(NativeDatabase.memory());
      try {
        final raw = '银狐守着石桥，林舟沿小路归来。🙂\n\n' * 1400;
        final assembler = BlockAssembler();
        final blocks = [...assembler.add(raw), ...assembler.finish()];
        final book = await store.addBook('进度与历史', '/navigation.txt');
        await store.addBlocks(book, blocks);
        await store.setState(book, 'ready');
        await tester.pumpWidget(
          BanduApp(store: store, library: Directory.systemTemp),
        );
        await settleDatabase(tester);
        await tester.ensureVisible(find.text('进度与历史'));
        await tester.tap(find.text('进度与历史'));
        await settleDatabase(tester);
        await tester.pump(const Duration(seconds: 3));
        await settleDatabase(tester);
        expect((await store.readingVisits(bookId: book)).length, 1);
        await tester.tap(find.byTooltip('更多'));
        await tester.pumpAndSettle();
        await tester.ensureVisible(find.text('跳转阅读进度'));
        await tester.tap(find.text('跳转阅读进度'));
        await tester.pumpAndSettle();
        await tester.enterText(
          find.byKey(const ValueKey('progress-percent')),
          '75',
        );
        await tester.tap(find.widgetWithText(FilledButton, '跳转'));
        await settleDatabase(tester);
        final later = (await store.readingState(book)).offset;
        expect(later, closeTo(raw.length * .75, 500));
        await tester.pump(const Duration(seconds: 3));
        await settleDatabase(tester);
        final gap = raw.length ~/ 2;
        expect(await store.readRanges(book, gap, gap + 100), isEmpty);
        expect((await store.readingVisits(bookId: book)).length, 2);
        await tester.tap(find.byTooltip('更多'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('阅读历史'));
        await settleDatabase(tester);
        expect(find.byType(ReadingHistoryPage), findsOneWidget);
        final old = find.widgetWithText(ListTile, '进度与历史').last;
        await tester.ensureVisible(old);
        await tester.tap(old);
        await settleDatabase(tester);
        expect(find.byType(ReadingHistoryPage), findsNothing);
        expect((await store.readingState(book)).offset, lessThan(1000));
        expect(
          await store.permitsSource(
            book,
            SourceRange(later, later + 2),
            visible: const [],
            position: 0,
          ),
          false,
        );
        expect(await store.readRanges(book, gap, gap + 100), isEmpty);
        expect(
          (await store.readStatistics(book)).units,
          lessThan(raw.length ~/ 2),
        );
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await store.close();
      }
    },
  );
}
