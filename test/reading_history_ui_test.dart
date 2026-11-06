import 'dart:io';

import 'package:bandu_reader/core/epub_source.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/main.dart';
import 'package:bandu_reader/ui/continuous_reader.dart';
import 'package:bandu_reader/ui/reading_history_page.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'ai_repository_test.dart' show MemoryVault;
import 'helpers/real_ui_wait.dart';
import 'reading_workflow_test.dart' show closeTestStore, settleDatabase;

void main() {
  for (final oldOrdinal in [0, 999]) {
    testWidgets(
      'text history at a split boundary ignores stale chapter $oldOrdinal',
      (tester) async {
        final root = (await tester.runAsync(
          () => Directory.systemTemp.createTemp('bandu-history-boundary-'),
        ))!;
        final store = ReaderStore.forTest(NativeDatabase.memory());
        late int id;
        await tester.runAsync(() async {
          id = await store.addBook('历史边界', '/owned-history.txt');
          await store.addBlocks(id, [const TextBlock(0, 0, '甲乙丙丁戊己')]);
          await store.addChapters(id, [
            const ChapterEntry('前半', '', 0, 3),
            const ChapterEntry('后半', '', 3, 6),
          ]);
          await store.setState(id, 'ready');
          await store.saveReadingState(
            id,
            const ReadingState(offset: 0, chapterOrdinal: 0),
          );
          await store.recordReadingVisit(
            id,
            'old-before-directory-edit',
            3,
            chapterOrdinal: oldOrdinal,
          );
        });
        try {
          await tester.pumpWidget(
            BanduApp(
              store: store,
              library: Directory('${root.path}/originals'),
              container: root,
              vault: MemoryVault(),
              requestFactory: () =>
                  throw StateError('Local history never calls a model'),
            ),
          );
          await waitForRealUi(
            tester,
            () => find.byKey(ValueKey('shelf-open-$id')).evaluate().isNotEmpty,
          );
          await tester.tap(find.byKey(ValueKey('shelf-open-$id')));
          await settleDatabase(tester);
          await tester.tap(find.byTooltip('更多'));
          await tester.pumpAndSettle();
          await tester.tap(find.text('阅读历史'));
          final row = find.byWidgetPredicate(
            (w) =>
                w is ListTile &&
                w.subtitle is Text &&
                ((w.subtitle as Text).data ?? '').contains('位置 50.0%'),
          );
          await waitForRealUi(
            tester,
            () =>
                find.byType(ReadingHistoryPage).evaluate().isNotEmpty &&
                row.evaluate().isNotEmpty,
          );
          await tester.tap(row.first);
          await settleDatabase(tester);
          final reader = tester.widget<ContinuousReader>(
            find.byType(ContinuousReader),
          );
          expect(reader.chapter.ordinal, 1);
          expect(reader.targetOffset, 3);
          expect(
            (await tester.runAsync(() => store.readingState(id)))!.offset,
            3,
          );
          expect(
            (await tester.runAsync(() => store.usageTotals()))!.attempts,
            0,
          );
          expect(tester.takeException(), isNull);
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          await closeTestStore(tester, store);
          await tester.runAsync(() => root.delete(recursive: true));
        }
      },
    );
  }

  testWidgets(
    'ordinary text EOF history is rejected instead of clamping into the last chapter',
    (tester) async {
      final root = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('bandu-history-invalid-end-'),
      ))!;
      final store = ReaderStore.forTest(NativeDatabase.memory());
      late int id;
      await tester.runAsync(() async {
        id = await store.addBook('普通文字末尾', '/owned-history.txt');
        await store.addBlocks(id, [const TextBlock(0, 0, '甲乙丙丁戊己')]);
        await store.addChapters(id, [const ChapterEntry('正文', '', 0, 6)]);
        await store.setState(id, 'ready');
        // An old imported record is deliberately inconsistent. The UI must reject
        // its out-of-range coordinate even though its ordinal still exists.
        await store.customStatement(
          '''INSERT INTO reading_visits(book_id,session,position,chapter_ordinal,created,updated)
        VALUES(?,?,6,0,?,?)''',
          [
            id,
            'old-invalid-end',
            '2026-10-01T00:00:00Z',
            '2026-10-01T00:00:00Z',
          ],
        );
      });
      try {
        await tester.pumpWidget(
          BanduApp(
            store: store,
            library: Directory('${root.path}/originals'),
            container: root,
            vault: MemoryVault(),
            requestFactory: () => throw StateError('No network'),
          ),
        );
        await waitForRealUi(
          tester,
          () => find.byKey(ValueKey('shelf-open-$id')).evaluate().isNotEmpty,
        );
        await tester.tap(find.byKey(ValueKey('shelf-open-$id')));
        await settleDatabase(tester);
        await tester.tap(find.byTooltip('更多'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('阅读历史'));
        final row = find.byWidgetPredicate(
          (w) =>
              w is ListTile &&
              w.subtitle is Text &&
              ((w.subtitle as Text).data ?? '').contains('位置 100.0%'),
        );
        await waitForRealUi(tester, () => row.evaluate().isNotEmpty);
        await tester.tap(row.first);
        await settleDatabase(tester);
        expect(find.textContaining('历史位置与当前书籍不匹配'), findsOneWidget);
        expect(
          tester
              .widget<ContinuousReader>(find.byType(ContinuousReader))
              .targetOffset,
          0,
        );
        expect((await tester.runAsync(() => store.usageTotals()))!.attempts, 0);
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await closeTestStore(tester, store);
        await tester.runAsync(() => root.delete(recursive: true));
      }
    },
  );
}
