import 'dart:ui' show PointerDeviceKind;

import 'package:bandu_reader/core/epub_navigation.dart';
import 'package:bandu_reader/core/read_scope.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/ui/chapter_sheet.dart';
import 'package:bandu_reader/ui/epub_surface.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';

import 'reading_workflow_test.dart' show settleDatabase, closeTestStore;

void main() {
  test('window link index keeps long overlaps, zero-width images and excludes adjacent labels', () {
    final index = EpubLinkIndex(const [
      EpubLinkSpan(1, 0, 100, 1, false),
      EpubLinkSpan(2, 2, 3, 1, false),
      EpubLinkSpan(3, 50, 50, 1, false),
      EpubLinkSpan(4, 80, 90, 1, false),
    ]);
    expect(index.overlapping(49, 51).map((l) => l.id), [1, 3]);
    expect(index.overlapping(90, 99).map((l) => l.id), [1]);
  });
  testWidgets(
    'drag selection across a clickable link retains canonical offsets and never navigates',
    (tester) async {
      const text = '开端文字注释结束。\n\n另一段原文继续。';
      SourceSelection? selection;
      var calls = 0;
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(platform: TargetPlatform.windows),
          home: Scaffold(
            body: EpubSurface(
              window: const ReadingWindow(
                1,
                [TextBlock(0, 100, text)],
                epubPath: '/synthetic.epub',
                links: [EpubLinkSpan(1, 101, 106, 1, true)],
              ),
              fontSize: 20,
              onSelection: (s) => selection = s,
              onLink: (_) => calls++,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final paragraphs = tester
          .renderObjectList<RenderParagraph>(find.byType(RichText))
          .where(
            (p) =>
                p.text.toPlainText().contains('原文') ||
                p.text.toPlainText().contains('开端'),
          )
          .toList();
      Offset point(RenderParagraph p, int at) => p.localToGlobal(
        p.getOffsetForCaret(TextPosition(offset: at), Rect.zero) +
            const Offset(0, 12),
      );
      final gesture = await tester.startGesture(
        point(paragraphs[0], 1),
        kind: PointerDeviceKind.mouse,
      );
      await tester.pump(const Duration(milliseconds: 30));
      await gesture.moveTo(point(paragraphs[1], 5));
      await tester.pump();
      await gesture.up();
      await tester.pumpAndSettle();
      expect(calls, 0);
      expect(selection, isNotNull);
      expect(selection!.start, 101);
      final end = text.indexOf('另一段') + 5;
      expect(selection!.end, 100 + end);
      expect(selection!.text, text.substring(1, end));
      expect(tester.takeException(), isNull);
    },
  );
  testWidgets(
    'Android long press selects link text without following the link',
    (tester) async {
      const text = '银狐查看注释文字后继续前行。';
      SourceSelection? chosen;
      var navigations = 0;
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(platform: TargetPlatform.android),
          home: Scaffold(
            body: EpubSurface(
              window: const ReadingWindow(
                1,
                [TextBlock(0, 100, text)],
                epubPath: '/synthetic.epub',
                links: [EpubLinkSpan(1, 102, 108, 1, true)],
              ),
              fontSize: 20,
              onSelection: (s) => chosen = s,
              onLink: (_) => navigations++,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final paragraph = tester
          .renderObjectList<RenderParagraph>(find.byType(RichText))
          .firstWhere((p) => p.text.toPlainText().contains('银狐'));
      final point = paragraph.localToGlobal(
        paragraph.getOffsetForCaret(const TextPosition(offset: 4), Rect.zero) +
            const Offset(4, 12),
      );
      await tester.longPressAt(point);
      await tester.pumpAndSettle();
      expect(navigations, 0);
      expect(chosen, isNotNull);
      expect(chosen!.end, greaterThan(chosen!.start));
      expect(
        chosen!.text,
        text.substring(chosen!.start - 100, chosen!.end - 100),
      );
      expect(tester.takeException(), isNull);
    },
  );
  testWidgets('publisher directory hides unread titles in text and semantics', (
    tester,
  ) async {
    final store = ReaderStore.forTest(NativeDatabase.memory()),
        semantics = tester.ensureSemantics();
    try {
      final book = (await tester.runAsync(() async {
        final id = await store.addBook('导航标题', '/synthetic.epub');
        await store.addBlocks(id, [TextBlock(0, 0, '字' * 50)]);
        await store.addEpubAnchors(id, const [
          EpubAnchor(EpubTarget('book.xhtml', 'read'), 0),
          EpubAnchor(EpubTarget('book.xhtml', 'unread'), 30),
        ]);
        await store.finishEpubNavigation(id, const [
          EpubNavEntry(0, null, 0, '已读标题', EpubTarget('book.xhtml', 'read')),
          EpubNavEntry(
            1,
            null,
            0,
            '未读秘密标题',
            EpubTarget('book.xhtml', 'unread'),
          ),
        ], '');
        await store.markRead(id, const [SourceRange(0, 3)]);
        return id;
      }))!;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ChapterSheet(
              store: store,
              bookId: book,
              hideUnreadTitles: true,
              ceiling: 10,
            ),
          ),
        ),
      );
      await settleDatabase(tester);
      expect(find.text('已读标题'), findsOneWidget);
      expect(find.text('未读秘密标题'), findsNothing);
      expect(find.bySemanticsLabel('未读秘密标题'), findsNothing);
      expect(find.text('未读章节'), findsOneWidget);
      expect(tester.takeException(), isNull);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      await closeTestStore(tester, store);
      semantics.dispose();
    }
  });
}
