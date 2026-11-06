import 'dart:io';

import 'package:bandu_reader/core/epub_source.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/reader_experience.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/reading_options.dart';
import 'package:bandu_reader/data/shelf_repository.dart';
import 'package:bandu_reader/ui/continuous_reader.dart';
import 'package:bandu_reader/ui/epub_surface.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'helpers/real_ui_wait.dart';

void main() {
  for (final size in [
    const Size(393, 852),
    const Size(852, 393),
    const Size(800, 1280),
    const Size(1280, 800),
  ]) {
    testWidgets(
      'paged controls, keyboard, swipe and editing guard fit $size',
      (tester) async {
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        final store = ReaderStore.forTest(NativeDatabase.memory());
        final text = List.generate(
          90,
          (i) => '第$i段：银狐与朋友继续前行，在河岸寻找昨日遗落的地图。👩🏽‍🚀',
        ).join('\n\n');
        final data = (await tester.runAsync(() async {
          final id = await store.addBook('分页', 'fixture.txt'),
              assembler = BlockAssembler();
          final blocks = [...assembler.add(text), ...assembler.finish()];
          await store.addBlocks(id, blocks);
          await store.addChapters(id, [
            ChapterEntry('当前章节', '', 0, text.length),
          ]);
          await store.setState(id, 'ready');
          return (id, blocks.last.ordinal);
        }))!;
        var experience = const ReaderExperience(readingMode: 'paged');
        var position = 0;
        final errors = <String>[], selections = <SourceSelection>[];
        late StateSetter rebuild;
        bool enabled(String name) =>
            find.byKey(ValueKey(name)).evaluate().isNotEmpty &&
            tester.widget<IconButton>(find.byKey(ValueKey(name))).onPressed !=
                null;
        Future<void> readerFocus() async {
          final rect = tester.getRect(
            find.byKey(const ValueKey('chapter-scroll')),
          );
          await tester.tapAt(rect.center);
          await tester.pump();
        }

        try {
          await tester.pumpWidget(
            MaterialApp(
              home: Scaffold(
                body: StatefulBuilder(
                  builder: (context, setState) {
                    rebuild = setState;
                    return Column(
                      children: [
                        Expanded(
                          child: ContinuousReader(
                            store: store,
                            bookId: data.$1,
                            chapter: ChapterEntry('当前章节', '', 0, text.length),
                            firstOrdinal: 0,
                            lastOrdinal: data.$2,
                            targetOrdinal: 0,
                            targetOffset: 0,
                            fontSize: 18,
                            options: const ReadingOptions(
                              margin: 12,
                              lineHeight: 1.6,
                            ),
                            experience: experience,
                            onSelection: selections.add,
                            onPosition: (p) => position = p,
                            onError: errors.add,
                          ),
                        ),
                        const SizedBox(
                          height: 48,
                          child: TextField(
                            key: ValueKey('outside-reader-input'),
                          ),
                        ),
                      ],
                    );
                  },
                ),
              ),
            ),
          );
          await waitForRealUi(tester, () => enabled('reader-page-next'));
          final first = position;
          await tester.tap(find.byKey(const ValueKey('reader-page-next')));
          await waitForRealUi(
            tester,
            () => position > first && enabled('reader-page-prev'),
          );
          await tester.tap(find.byKey(const ValueKey('reader-page-prev')));
          await waitForRealUi(
            tester,
            () => position == first && enabled('reader-page-next'),
          );
          await readerFocus();
          await tester.sendKeyEvent(LogicalKeyboardKey.pageDown);
          await waitForRealUi(
            tester,
            () => position > first && enabled('reader-page-prev'),
          );
          final beforeEdit = position;
          await tester.tap(find.byKey(const ValueKey('outside-reader-input')));
          await tester.pumpAndSettle();
          await tester.sendKeyEvent(LogicalKeyboardKey.pageDown);
          await tester.pumpAndSettle();
          expect(position, beforeEdit);
          await readerFocus();
          await tester.fling(
            find.byKey(const ValueKey('chapter-scroll')),
            const Offset(-180, 0),
            800,
          );
          await waitForRealUi(
            tester,
            () => position > beforeEdit && enabled('reader-page-next'),
            reason:
                'Swipe before=$beforeEdit current=$position selections=${selections.map((s) => s.text).toList()}',
          );
          final viewport = tester.getRect(
            find.byKey(const ValueKey('chapter-scroll')),
          );
          final surface = tester
              .stateList<EpubSurfaceState>(find.byType(EpubSurface))
              .firstWhere((s) => s.visibleRanges(viewport).isNotEmpty);
          final visible = surface.visibleRanges(viewport).first;
          final point =
              surface.pointForSource(visible.start + 5)! + const Offset(0, 5);
          await tester.longPressAt(point);
          await waitForRealUi(
            tester,
            () => selections.isNotEmpty,
            reason: 'Long press must still select text in paged mode',
          );
          final selectedPosition = position;
          await tester.sendKeyEvent(LogicalKeyboardKey.pageDown);
          await tester.pump(const Duration(milliseconds: 250));
          expect(position, selectedPosition);
          tester
              .state<SelectionAreaState>(find.byType(SelectionArea))
              .selectableRegion
              .clearSelection();
          await tester.pump();
          final beforeMode = position;
          rebuild(
            () => experience = experience.copyWith(readingMode: 'scroll'),
          );
          await tester.pumpAndSettle();
          expect(find.byKey(const ValueKey('reader-page-next')), findsNothing);
          await tester.drag(
            find.byKey(const ValueKey('chapter-scroll')),
            const Offset(0, -150),
          );
          await waitForRealUi(tester, () => position > beforeMode);
          expect(errors, isEmpty);
          expect(
            (await tester.runAsync(() => store.usageTotals()))!.attempts,
            0,
          );
          expect(tester.takeException(), isNull);
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.runAsync(store.close);
        }
      },
      variant: TargetPlatformVariant({
        TargetPlatform.windows,
        TargetPlatform.android,
      }),
    );
  }
  test('paging preferences are per book, compatible with old settings, and preserve progress', () async {
    final store = ReaderStore.forTest(NativeDatabase.memory());
    final shelf = ShelfRepository(
      store,
      Directory('unused-paging-preferences'),
    );
    try {
      final a = await store.addBook('one', 'one.txt'),
          b = await store.addBook('two', 'two.txt');
      await store.addBlocks(a, [TextBlock(0, 0, '原文' * 200)]);
      await store.setState(a, 'ready');
      await store.saveReadingState(a, const ReadingState(offset: 342));
      await shelf.saveExperience(
        a,
        const ReaderExperience(
          readingMode: 'paged',
          pageAnimation: 'slide',
          tapToTurn: false,
          swipeToTurn: true,
          volumePageTurns: true,
        ),
      );
      final first = await shelf.experience(a),
          second = await shelf.experience(b);
      expect(first.readingMode, 'paged');
      expect(first.pageAnimation, 'slide');
      expect(first.volumePageTurns, true);
      expect(second.readingMode, 'scroll');
      expect(second.volumePageTurns, false);
      expect((await store.readingState(a)).offset, 342);
      expect(ReaderExperience.decode('{}').readingMode, 'scroll');
      expect(
        () => const ReaderExperience(readingMode: 'unbounded').validate(),
        throwsArgumentError,
      );
      expect(
        () => const ReaderExperience(pageAnimation: 'unknown').validate(),
        throwsArgumentError,
      );
    } finally {
      await store.close();
    }
  });
}
