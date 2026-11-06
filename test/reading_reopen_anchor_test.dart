import 'package:bandu_reader/core/epub_source.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/ui/continuous_reader.dart';
import 'package:bandu_reader/ui/epub_surface.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'reading_workflow_test.dart' show settleDatabase;

void main() {
  for (final platform in [TargetPlatform.android, TargetPlatform.windows]) {
    testWidgets(
      'reopening near chapter end preserves the requested offset until the user scrolls on $platform',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(700, 600));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        final store = ReaderStore.forTest(NativeDatabase.memory());
        final text = List.generate(
          100,
          (i) => '第 $i 段，银狐在河岸等候旅人，旧信尚未读完。\n\n',
        ).join();
        final id = await store.addBook('末尾恢复', '/restore.txt');
        await store.addBlocks(id, [TextBlock(0, 0, text)]);
        final requested = text.indexOf('第 98 段');
        var remembered = requested;
        for (var cycle = 0; cycle < 3; cycle++) {
          await tester.pumpWidget(
            MaterialApp(
              home: Scaffold(
                body: ContinuousReader(
                  key: ValueKey(cycle),
                  store: store,
                  bookId: id,
                  chapter: ChapterEntry('末尾', '', 0, text.length),
                  firstOrdinal: 0,
                  lastOrdinal: 0,
                  targetOrdinal: 0,
                  targetOffset: remembered,
                  fontSize: 22,
                  onSelection: (_) {},
                  onPosition: (p) {
                    remembered = p;
                  },
                  onError: (e) => fail(e),
                ),
              ),
            ),
          );
          await settleDatabase(tester);
          final viewport = tester.getRect(
                find.byKey(const ValueKey('chapter-scroll')),
              ),
              body = tester.state<EpubSurfaceState>(find.byType(EpubSurface));
          final point = body.pointForSource(requested);
          expect(point, isNotNull);
          expect(viewport.contains(point! + const Offset(0, 8)), true);
          expect(
            body.anchorAt(viewport.top + 1)!.offset,
            lessThan(requested),
            reason: 'Fixture must actually hit the end-of-chapter scroll clamp',
          );
          expect(
            remembered,
            requested,
            reason: 'Opening without scrolling must not overwrite the requested reading anchor',
          );
        }
        await tester.drag(
          find.byKey(const ValueKey('chapter-scroll')),
          const Offset(0, 300),
        );
        await settleDatabase(tester);
        expect(
          remembered,
          lessThan(requested),
          reason: 'Genuine user scrolling must resume normal position tracking',
        );
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
        await store.close();
      },
      variant: TargetPlatformVariant({platform}),
    );
  }
}
