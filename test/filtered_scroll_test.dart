import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/core/text_filter_policy.dart';
import 'package:bandu_reader/core/epub_source.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/ui/continuous_reader.dart';
import 'package:bandu_reader/ui/epub_surface.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'reading_workflow_test.dart' show settleDatabase;

class _Store extends ReaderStore {
  _Store() : super.forTest(NativeDatabase.memory());
  int windows = 0;
  @override
  Future<ReadingWindow> window(
    int bookId,
    int first, {
    int count = 4,
    ChapterEntry? epubChapter,
  }) {
    windows++;
    return super.window(bookId, first, count: count, epubChapter: epubChapter);
  }
}

void main() {
  for (final filtered in [false, true]) {
    testWidgets(
      'entire ${filtered ? 'filtered' : 'whitespace'} chapter remains lazy, updates position and does not count as read',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(393, 852));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        final store = _Store();
        final id = await store.addBook('空白章节', 'source.txt');
        final body = filtered ? '广告' * 2048 : ' ' * 4096;
        await store.addBlocks(id, [
          for (var i = 0; i < 200; i++) TextBlock(i, i * body.length, body),
        ]);
        await store.setState(id, 'ready');
        if (filtered) {
          await store.saveTextFilters(id, [const TextFilterRule('广告')]);
        }
        var position = 0, reads = 0;
        String? error;
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: ContinuousReader(
                store: store,
                bookId: id,
                chapter: ChapterEntry('测试', '', 0, body.length * 200),
                firstOrdinal: 0,
                lastOrdinal: 199,
                targetOrdinal: 0,
                targetOffset: 0,
                fontSize: 20,
                onSelection: (_) {},
                onPosition: (p) => position = p,
                onError: (e) => error = e,
                onVisible: (r) => expect(r, isEmpty),
                onRead: (_) => reads++,
              ),
            ),
          ),
        );
        for (var i = 0; i < 6; i++) {
          await settleDatabase(tester);
        }
        final initialReads = store.windows;
        expect(initialReads, lessThan(60));
        expect(
          find.byType(EpubSurface).evaluate().length,
          inInclusiveRange(1, 28),
        );
        final scroll = tester
            .widget<CustomScrollView>(
              find.byKey(const ValueKey('chapter-scroll')),
            )
            .controller!;
        scroll.jumpTo(500);
        for (var i = 0; i < 6; i++) {
          await settleDatabase(tester);
        }
        expect(position, greaterThan(0));
        expect(store.windows, lessThan(80));
        final mounted = tester
            .widgetList<EpubSurface>(find.byType(EpubSurface))
            .toList();
        expect(mounted.length, lessThanOrEqualTo(28));
        expect(
          mounted.fold<int>(0, (n, w) => n + w.window.text.length),
          lessThanOrEqualTo(28 * 8192),
        );
        expect(reads, 0);
        expect(error, isNull);
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
        await store.close();
      },
    );
  }
}
