import 'dart:convert';
import 'dart:io';
import 'dart:ui' show PointerDeviceKind;

import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/data/book_import.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/main.dart';
import 'package:bandu_reader/ui/continuous_reader.dart';
import 'package:bandu_reader/ui/reading_marks_page.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';

import 'helpers/painted_source_marks.dart';
import 'helpers/real_ui_wait.dart';
import 'helpers/reveal_control.dart';
import 'reading_workflow_test.dart' show closeTestStore;

void main() {
  testWidgets(
    'actual source jump highlight expires without clearing pointer selection, moving source or removing saved paint',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1280, 800);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      final root = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('bandu-navigation-highlight-'),
      ))!;
      final store = ReaderStore.forTest(NativeDatabase.memory());
      final text =
          '第一章 原文\n\n${List.generate(100, (i) => '段落$i：银狐走过石桥，旅人记下原来的位置和新的思考。').join('\n\n')}';
      final target = text.indexOf('段落30');
      final book = (await tester.runAsync(() async {
        final result = await BookImportJob(
          store,
          Directory('${root.path}/originals'),
        ).run('来源高亮.txt', Stream.value(utf8.encode(text)));
        expect(result.status, BookImportStatus.imported);
        final book = result.bookId!;
        await store.saveAnalysisOptions(book, 'none', '');
        await AiRepository(store).saveSettings(
          book,
          const CompanionSettings(strict: false, recall: false),
        );
        await store.saveQuote(await store.selection(book, target, target + 20));
        return book;
      }))!;
      var requests = 0;
      Future<void> tap(Finder finder) async {
        await revealControl(tester, finder);
        expect(finder.hitTestable(), findsOneWidget);
        await tester.tap(finder);
      }

      ContinuousReader reader() =>
          tester.widget<ContinuousReader>(find.byType(ContinuousReader));
      try {
        await tester.pumpWidget(
          BanduApp(
            store: store,
            library: Directory('${root.path}/originals'),
            container: root,
            requestFactory: () {
              requests++;
              throw StateError('Navigation must not request AI');
            },
          ),
        );
        final open = find.byKey(ValueKey('shelf-open-$book'));
        await waitForRealUi(tester, () => open.evaluate().isNotEmpty);
        await tap(open);
        await waitForRealUi(
          tester,
          () => find.byType(ContinuousReader).evaluate().isNotEmpty,
        );
        await tap(find.byTooltip('更多'));
        await waitForRealUi(
          tester,
          () => find.text('书签、划线与笔记').evaluate().isNotEmpty,
        );
        await tap(find.text('书签、划线与笔记'));
        await waitForRealUi(
          tester,
          () =>
              find.byType(ReadingMarksPage).evaluate().isNotEmpty &&
              find.text('回到原文').evaluate().isNotEmpty,
        );
        await tap(find.text('回到原文'));
        await waitForRealUi(
          tester,
          () =>
              find.byType(ReadingMarksPage).evaluate().isEmpty &&
              reader().highlight != null,
        );
        expect(reader().highlight!.start, target);
        expect(
          find.byKey(const ValueKey('return-reader-navigation')),
          findsOneWidget,
        );
        await waitForRealUi(
          tester,
          () => paintedSourceMarks(tester).isNotEmpty,
        );
        final paragraph = tester
            .renderObjectList<RenderParagraph>(find.byType(RichText))
            .firstWhere((p) => p.text.toPlainText().startsWith('段落30'));
        Offset point(int offset) => paragraph.localToGlobal(
          paragraph.getOffsetForCaret(TextPosition(offset: offset), Rect.zero) +
              const Offset(0, 10),
        );
        final gesture = await tester.startGesture(
          point(2),
          kind: PointerDeviceKind.mouse,
        );
        await gesture.moveTo(point(14));
        await tester.pump(const Duration(milliseconds: 40));
        await gesture.up();
        await waitForRealUi(
          tester,
          () => paragraph.selections.any((s) => !s.isCollapsed),
        );
        final selected = List<TextSelection>.of(paragraph.selections);
        final state = tester.state(find.byType(ContinuousReader));
        final scroll = tester
            .widget<CustomScrollView>(
              find.byKey(const ValueKey('chapter-scroll')),
            )
            .controller!;
        final pixels = scroll.offset;
        final viewport = tester.getRect(
          find.byKey(const ValueKey('chapter-scroll')),
        );
        final sourceOffset = reader().targetOffset;
        expect(reader().highlight, isNotNull);
        await tester.pump(const Duration(seconds: 3));
        await tester.pump();
        expect(reader().highlight, isNull);
        expect(tester.state(find.byType(ContinuousReader)), same(state));
        expect(scroll.offset, pixels);
        expect(
          tester.getRect(find.byKey(const ValueKey('chapter-scroll'))),
          viewport,
        );
        expect(reader().targetOffset, sourceOffset);
        expect(paragraph.selections, selected);
        expect(paintedSourceMarks(tester), isNotEmpty);
        expect(requests, 0);
        final preserved = (await tester.runAsync(
          () async => (
            await store.quotes(book),
            await store.usageTotals(),
            await store.readRanges(book, 100, target - 100),
          ),
        ))!;
        expect(preserved.$1.single.start, target);
        expect(preserved.$1.single.text, text.substring(target, target + 20));
        expect(preserved.$2.attempts, 0);
        expect(preserved.$3, isEmpty);
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await closeTestStore(tester, store);
        await tester.runAsync(() => root.delete(recursive: true));
      }
    },
    variant: TargetPlatformVariant.only(TargetPlatform.windows),
  );
}
