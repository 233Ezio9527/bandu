import 'dart:ui' show PointerDeviceKind;

import 'package:bandu_reader/core/epub_source.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/reading_options.dart';
import 'package:bandu_reader/ui/continuous_reader.dart';
import 'package:bandu_reader/ui/epub_surface.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'helpers/real_ui_wait.dart';
import 'reading_workflow_test.dart' show settleDatabase, closeTestStore;

void main() {
  WidgetController.hitTestWarningShouldBeFatal = true;
  testWidgets(
    'real over-limit selection clears prior parent source and custom copy',
    (tester) async {
      // Keep a long selection fully rendered so this regression exercises the
      // real selection registry without depending on drag-autoscroll timing.
      // Font, margins and line height stay inside supported reading settings.
      await tester.binding.setSurfaceSize(const Size(4096, 4096));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final store = ReaderStore.forTest(NativeDatabase.memory());
      final blocks = List.generate(12, (ordinal) {
        final marker = 'BLOCK${ordinal.toString().padLeft(2, '0')} ';
        return TextBlock(
          ordinal,
          ordinal * 4096,
          '${marker.padRight(4095, 'x')}\n',
        );
      });
      final body = blocks.map((block) => block.text).join();
      final book = (await tester.runAsync(
        () => store.addBook('超限选区样本', '/synthetic-selection.txt'),
      ))!;
      await tester.runAsync(() async {
        await store.addBlocks(book, blocks);
        await store.setState(book, 'ready');
      });
      SourceSelection? parentSelection;
      final rejected = <String>[], errors = <String>[];
      final clipboardWrites = <String>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.setData') {
            clipboardWrites.add((call.arguments as Map)['text'] as String);
          }
          if (call.method == 'Clipboard.hasStrings') {
            return {'value': clipboardWrites.isNotEmpty};
          }
          return null;
        },
      );
      addTearDown(() {
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        );
      });
      try {
        await tester.pumpWidget(
          MaterialApp(
            theme: ThemeData(platform: TargetPlatform.windows),
            home: Scaffold(
              body: ContinuousReader(
                store: store,
                bookId: book,
                chapter: ChapterEntry('正文', '', 0, body.length),
                firstOrdinal: 0,
                lastOrdinal: blocks.length - 1,
                targetOrdinal: 0,
                targetOffset: 0,
                fontSize: 14,
                options: const ReadingOptions(
                  margin: 16,
                  lineHeight: 1.2,
                  paragraphGap: 0,
                  firstLineIndent: 0,
                ),
                onSelection: (source) => parentSelection = source,
                onSelectionRejected: (message) {
                  rejected.add(message);
                  parentSelection = null;
                },
                onPosition: (_) {},
                onError: errors.add,
              ),
            ),
          ),
        );
        Offset? point(int offset) {
          for (final element in find.byType(EpubSurface).evaluate()) {
            final surface = element.widget as EpubSurface;
            if (surface.window.start <= offset &&
                offset < surface.window.start + surface.window.text.length) {
              return (tester.state<EpubSurfaceState>(find.byWidget(surface)))
                  .pointForSource(offset);
            }
          }
          return null;
        }

        const aStart = 12, aEnd = 35, rejectedEnd = 40000;
        await waitForRealUi(tester, () {
          final start = point(0), end = point(rejectedEnd);
          if (start == null || end == null) return false;
          final viewport = tester.getRect(
            find.byKey(const ValueKey('chapter-scroll')),
          );
          return viewport.contains(start + const Offset(0, 7)) &&
              viewport.contains(end + const Offset(0, 7));
        }, reason: 'Both real long-selection glyph endpoints must be rendered');
        await settleDatabase(tester);

        Future<void> drag(int from, int to) async {
          final start = point(from), end = point(to);
          expect(start, isNotNull);
          expect(end, isNotNull);
          final gesture = await tester.startGesture(
            start! + const Offset(0, 7),
            kind: PointerDeviceKind.mouse,
          );
          await tester.pump(const Duration(milliseconds: 30));
          await gesture.moveTo(end! + const Offset(0, 7));
          await tester.pump(const Duration(milliseconds: 40));
          await gesture.up();
          await settleDatabase(tester);
        }

        Future<void> keyboardCopy() async {
          await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
          await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
          await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
          await tester.pump();
        }

        void customCopy() => Actions.invoke(
          tester.element(find.byType(SelectionArea)),
          CopySelectionTextIntent.copy,
        );

        await drag(aStart, aEnd);
        await waitForRealUi(tester, () => parentSelection != null);
        expect(parentSelection!.start, aStart);
        expect(parentSelection!.end, aEnd);
        expect(parentSelection!.text, body.substring(aStart, aEnd));
        customCopy();
        await tester.pump();
        expect(clipboardWrites, [body.substring(aStart, aEnd)]);
        clipboardWrites.clear();
        await keyboardCopy();
        expect(clipboardWrites, [body.substring(aStart, aEnd)]);
        clipboardWrites.clear();

        expect(rejectedEnd, greaterThan(32768));
        await drag(0, rejectedEnd);
        await waitForRealUi(tester, () => rejected.isNotEmpty);
        expect(rejected, ['每次选文最多 32768 个 UTF-16 单元，请缩短选区']);
        expect(errors, contains(rejected.single));
        expect(parentSelection, isNull);
        // Invoke the production ContinuousReader copy action explicitly as
        // well as Ctrl+C. A cleared native registry alone must not hide a stale
        // _chosen that the application's custom copy command would still use.
        customCopy();
        await tester.pump();
        await keyboardCopy();
        expect(clipboardWrites, isEmpty);
        await settleDatabase(tester);
        expect(
          parentSelection,
          isNull,
          reason: 'No late async selection result',
        );
        expect(clipboardWrites, isEmpty);
        final canonical = (await tester.runAsync(
          () => store.selection(book, aStart, aEnd),
        ))!;
        expect(canonical.text, body.substring(aStart, aEnd));
        expect((await tester.runAsync(store.usageTotals))!.attempts, 0);
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await closeTestStore(tester, store);
      }
    },
  );
}
