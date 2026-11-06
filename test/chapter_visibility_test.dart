import 'dart:convert';

import 'package:bandu_reader/core/epub_source.dart';
import 'package:bandu_reader/core/read_scope.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/chapter_visibility.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/reading_options.dart';
import 'package:bandu_reader/ui/chapter_sheet.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'helpers/real_ui_wait.dart';

void main() {
  const entries = [
    ChapterEntry('开篇', '', 0, 10),
    ChapterEntry('跳过的秘密', '', 10, 20, ordinal: 1),
    ChapterEntry('后方实际已读', '', 20, 30, ordinal: 2),
  ];
  Future<int> fixture(ReaderStore store) async {
    final id = await store.addBook('本地标题', '/synthetic.txt');
    await store.addBlocks(id, [TextBlock(0, 0, '文' * 30)]);
    await store.addChapters(id, entries);
    await store.setState(id, 'ready');
    await store.markRead(id, [
      const SourceRange(0, 3),
      const SourceRange(20, 24),
    ]);
    return id;
  }

  test('title visibility respects current ceiling, historical read holes and current viewport', () async {
    final store = ReaderStore.forTest(NativeDatabase.memory());
    try {
      final id = await fixture(store);
      expect(await visibleChapterTitles(store, id, entries, ceiling: 10), {0});
      expect(await visibleChapterTitles(store, id, entries, ceiling: 30), {
        0,
        20,
      });
      expect(
        await visibleChapterTitles(
          store,
          id,
          entries,
          ceiling: 10,
          visible: [const SourceRange(11, 12)],
        ),
        {0, 10},
      );
      expect(
        await visibleChapterTitles(store, id, entries, ceiling: 0),
        isEmpty,
      );
      expect((await store.readStatistics(id)).units, 7);
    } finally {
      await store.close();
    }
  });
  test('hide-title setting defaults off and survives roundtrip', () {
    expect(const ReadingOptions().hideUnreadTitles, false);
    final old = const ReadingOptions().toJson()..remove('hideUnreadTitles');
    expect(ReadingOptions.decode(jsonEncode(old)).hideUnreadTitles, false);
    const hidden = ReadingOptions(hideUnreadTitles: true);
    expect(ReadingOptions.decode(jsonEncode(hidden.toJson())), hidden);
    expect(hidden, isNot(const ReadingOptions()));
  });
  testWidgets(
    'hidden titles do not appear in chapter text or semantics; default keeps titles',
    (tester) async {
      final store = ReaderStore.forTest(NativeDatabase.memory());
      final semantics = tester.ensureSemantics();
      final id = (await tester.runAsync(() => fixture(store)))!;
      try {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: ChapterSheet(
                store: store,
                bookId: id,
                hideUnreadTitles: true,
                ceiling: 10,
              ),
            ),
          ),
        );
        await waitForRealUi(
          tester,
          () => find.text('开篇').evaluate().isNotEmpty,
        );
        expect(find.text('未读章节'), findsNWidgets(2));
        expect(find.text('跳过的秘密'), findsNothing);
        expect(find.text('后方实际已读'), findsNothing);
        expect(find.bySemanticsLabel('跳过的秘密'), findsNothing);
        expect(find.bySemanticsLabel('后方实际已读'), findsNothing);
        expect(find.text('第 2 节'), findsOneWidget);
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: ChapterSheet(key: UniqueKey(), store: store, bookId: id),
            ),
          ),
        );
        await waitForRealUi(
          tester,
          () => find.text('跳过的秘密').evaluate().isNotEmpty,
        );
        expect(find.text('后方实际已读'), findsOneWidget);
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
        await tester.runAsync(store.close);
        semantics.dispose();
      }
    },
  );
}
