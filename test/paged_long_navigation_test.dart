import 'package:bandu_reader/core/epub_source.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/reader_experience.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/ui/continuous_reader.dart';
import 'package:bandu_reader/ui/epub_surface.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'helpers/real_ui_wait.dart';

void main() {
  testWidgets(
    'recycled groups return by canonical anchors and remain readable beyond the 64-page cache',
    (tester) async {
      tester.view.physicalSize = const Size(500, 650);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final store = ReaderStore.forTest(NativeDatabase.memory());
      final text = List.generate(
        10000,
        (i) => '段落$i，银狐与朋友沿着河岸前行，寻找昨日遗落的地图。👩🏽‍🚀\n\n',
      ).join();
      final data = (await tester.runAsync(() async {
        final id = await store.addBook('长章节分页', 'synthetic.txt'),
            assembler = BlockAssembler();
        final blocks = [...assembler.add(text), ...assembler.finish()];
        await store.addBlocks(id, blocks);
        await store.setState(id, 'ready');
        return (id, blocks.last.ordinal);
      }))!;
      var position = 0, peakSurfaces = 0;
      final errors = <String>[];
      bool ready(String key) =>
          find.byKey(ValueKey(key)).evaluate().isNotEmpty &&
          tester.widget<IconButton>(find.byKey(ValueKey(key))).onPressed !=
              null;
      Future<void> turn(int direction, int previous) async {
        final key = direction > 0 ? 'reader-page-next' : 'reader-page-prev';
        await tester.tap(find.byKey(ValueKey(key)));
        await waitForRealUi(
          tester,
          () =>
              ready(key) &&
              (direction > 0 ? position > previous : position < previous),
          reason:
              'Direction $direction from source $previous must advance to real content; errors=$errors',
        );
        final count = find.byType(EpubSurface).evaluate().length;
        if (count > peakSurfaces) peakSurfaces = count;
        final viewport = tester.getRect(
          find.byKey(const ValueKey('chapter-scroll')),
        );
        expect(
          tester
              .stateList<EpubSurfaceState>(find.byType(EpubSurface))
              .expand((s) => s.visibleRanges(viewport)),
          isNotEmpty,
        );
      }

      try {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: ContinuousReader(
                store: store,
                bookId: data.$1,
                chapter: ChapterEntry('超长章节', '', 0, text.length),
                firstOrdinal: 0,
                lastOrdinal: data.$2,
                targetOrdinal: 0,
                targetOffset: 0,
                fontSize: 18,
                experience: const ReaderExperience(readingMode: 'paged'),
                onSelection: (_) {},
                onPosition: (value) => position = value,
                onError: errors.add,
              ),
            ),
          ),
        );
        await waitForRealUi(tester, () => ready('reader-page-next'));
        final forward = [position];
        for (var i = 0; i < 120; i++) {
          await turn(1, position);
          forward.add(position);
        }
        expect(position, greaterThan(8192));
        for (var i = 0; i < 80; i++) {
          await turn(-1, position);
          if (i < 64) {
            expect(
              position,
              forward[forward.length - 2 - i],
              reason:
                  'Cached return $i must use its original source, not stale sliver pixels',
            );
          }
        }
        expect(position, greaterThan(0));
        expect(peakSurfaces, lessThanOrEqualTo(8));
        expect(errors, isEmpty);
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.runAsync(store.close);
      }
    },
  );
}
