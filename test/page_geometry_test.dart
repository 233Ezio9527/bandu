import 'package:bandu_reader/core/epub_presentation.dart';
import 'package:bandu_reader/core/read_scope.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/reading_options.dart';
import 'package:bandu_reader/ui/epub_surface.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final cases = <String, String>{
    'Chinese paragraphs': List.generate(
      35,
      (i) => '第$i段：银狐沿着河岸寻找朋友，桥上的风带来远方的消息。',
    ).join('\n\n'),
    'emoji and combining marks': List.generate(
      35,
      (i) => '$i 👩🏽‍🚀 family 👨‍👩‍👧‍👦 e\u0301 cafe\u0301 和狐狸一起走。',
    ).join('\n'),
    'mixed bidirectional runs': List.generate(
      35,
      (i) => '$i العربية ثعلب 123 中文 hello אבגדה。',
    ).join('\n'),
    'styles and hidden text':
        '高大的章节标题\n\n${List.generate(35, (i) => '段落 $i：狐狸与 REMOVE 朋友继续旅行。').join('\n\n')}',
  };
  for (final size in [const Size(220, 180), const Size(380, 290)]) {
    for (final entry in cases.entries) {
      testWidgets(
        'page geometry covers every permitted source grapheme ${entry.key} $size',
        (tester) async {
          final text = entry.value, hidden = <SourceRange>[];
          var found = text.indexOf('REMOVE');
          while (found >= 0) {
            hidden.add(SourceRange(found, found + 6));
            found = text.indexOf('REMOVE', found + 6);
          }
          final window = ReadingWindow(
            1,
            [TextBlock(0, 0, text)],
            hidden: hidden,
            presentation: entry.key == 'styles and hidden text'
                ? [const EpubRun(0, 8, EpubStyle(scale: 2.1, bold: true))]
                : const [],
          );
          final controller = ScrollController(),
              surface = GlobalKey<EpubSurfaceState>(),
              viewport = GlobalKey();
          try {
            await tester.pumpWidget(
              MaterialApp(
                home: Scaffold(
                  body: Center(
                    child: SizedBox(
                      key: viewport,
                      width: size.width,
                      height: size.height,
                      child: SingleChildScrollView(
                        controller: controller,
                        child: SelectionArea(
                          child: EpubSurface(
                            key: surface,
                            window: window,
                            embedded: true,
                            fontSize: 20,
                            options: const ReadingOptions(
                              lineHeight: 1.2,
                              firstLineIndent: 2,
                            ),
                            onSelection: (_) {},
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            );
            await tester.pumpAndSettle();
            final covered = <SourceRange>[];
            final boundaries = <int>{0};
            var offset = 0;
            for (final grapheme in text.characters) {
              offset += grapheme.length;
              boundaries.add(offset);
            }
            var ended = false, pages = 0;
            while (pages++ < 150) {
              final rect = tester.getRect(find.byKey(viewport)),
                  state = surface.currentState!;
              final next = state.pageBoundary(rect);
              final bottom = next?.visibleBottom ?? rect.bottom;
              final visible = Rect.fromLTRB(
                rect.left,
                rect.top,
                rect.right,
                bottom,
              );
              covered.addAll(state.visibleRanges(visible));
              if (next == null) {
                ended = true;
                break;
              }
              expect(
                boundaries.contains(next.anchor.offset),
                true,
                reason: 'Page anchor split a grapheme at ${next.anchor.offset}',
              );
              expect(next.advance, greaterThan(.5));
              final target = (controller.offset + next.advance)
                  .clamp(
                    controller.position.minScrollExtent,
                    controller.position.maxScrollExtent,
                  )
                  .toDouble();
              if ((target - controller.offset).abs() < .5) {
                ended = true;
                break;
              }
              controller.jumpTo(target);
              await tester.pumpAndSettle();
            }
            expect(
              ended,
              true,
              reason: 'Page geometry stopped making bounded progress',
            );
            final ranges = mergeRanges(covered);
            for (var i = 0; i < text.length; i++) {
              if (RegExp(r'\s').hasMatch(text[i]) ||
                  hidden.any((r) => i >= r.start && i < r.end)) {
                continue;
              }
              expect(
                ranges.any((r) => i >= r.start && i < r.end),
                true,
                reason:
                    'Source unit $i was skipped after $pages pages in ${entry.key}',
              );
            }
            expect(tester.takeException(), isNull);
          } finally {
            await tester.pumpWidget(const SizedBox.shrink());
            controller.dispose();
          }
        },
      );
    }
  }
  testWidgets(
    'oversized glyph lines still advance pixels without granting partial text',
    (tester) async {
      final controller = ScrollController(),
          surface = GlobalKey<EpubSurfaceState>(),
          viewport = GlobalKey();
      const text = '巨大标题\n\n后文继续。';
      try {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Center(
                child: SizedBox(
                  key: viewport,
                  width: 260,
                  height: 60,
                  child: SingleChildScrollView(
                    controller: controller,
                    child: EpubSurface(
                      key: surface,
                      embedded: true,
                      window: const ReadingWindow(
                        1,
                        [TextBlock(0, 0, text)],
                        presentation: [EpubRun(0, 4, EpubStyle(scale: 5))],
                      ),
                      fontSize: 32,
                      onSelection: (_) {},
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        var moved = false;
        for (var i = 0; i < 6; i++) {
          final next = surface.currentState!.pageBoundary(
            tester.getRect(find.byKey(viewport)),
          );
          if (next == null) {
            break;
          }
          expect(next.advance, greaterThan(.5));
          final target = (controller.offset + next.advance)
              .clamp(0.0, controller.position.maxScrollExtent)
              .toDouble();
          if (target <= controller.offset) {
            break;
          }
          moved = true;
          controller.jumpTo(target);
          await tester.pumpAndSettle();
        }
        expect(moved, true);
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        controller.dispose();
      }
    },
  );
}
