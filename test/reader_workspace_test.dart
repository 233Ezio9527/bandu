import 'package:bandu_reader/data/reader_experience.dart';
import 'package:bandu_reader/ui/reader_workspace.dart';
import 'package:bandu_reader/ui/reader_interaction_settings.dart';
import 'package:bandu_reader/ui/epub_surface.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/core/read_scope.dart';
import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  for (final size in [
    const Size(393, 852),
    const Size(852, 393),
    const Size(800, 1280),
    const Size(1280, 800),
  ]) {
    testWidgets(
      'five panel directions, split resize and normalized floating toolbar fit $size',
      (tester) async {
        await tester.binding.setSurfaceSize(size);
        addTearDown(() => tester.binding.setSurfaceSize(null));
        var value = const ReaderExperience(toolbarFloating: true);
        var saves = 0;
        var interacting = false;
        final toolbarKey = GlobalKey(),
            readerKey = GlobalKey(),
            panelKey = GlobalKey();
        late StateSetter update;
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: StatefulBuilder(
                builder: (context, setState) {
                  update = setState;
                  return ReaderWorkspace(
                    value: value,
                    toolbarKey: toolbarKey,
                    reader: SizedBox(
                      key: readerKey,
                      child: const Center(child: Text('正文')),
                    ),
                    panel: SizedBox(
                      key: panelKey,
                      child: const Center(child: Text('AI')),
                    ),
                    toolbar: const Text('解释当前内容 · 欸☝️🤓'),
                    onChange: (v) => setState(() => value = v),
                    onInteraction: (v) => interacting = v,
                    onSave: () => saves++,
                  );
                },
              ),
            ),
          ),
        );
        for (final side in ['auto', 'left', 'right', 'top', 'bottom']) {
          update(() => value = value.copyWith(panelSide: side));
          await tester.pumpAndSettle();
          final reader = tester.getRect(find.byKey(readerKey)),
              panel = tester.getRect(find.byKey(panelKey));
          if (side == 'top') {
            expect(panel.bottom, lessThanOrEqualTo(reader.top));
          } else if (side == 'bottom' ||
              (side == 'auto' &&
                  (defaultTargetPlatform == TargetPlatform.android ||
                      size.width < 600 && size.height >= 400))) {
            expect(reader.bottom, lessThanOrEqualTo(panel.top));
          } else if (side == 'left') {
            expect(panel.right, lessThanOrEqualTo(reader.left));
          } else {
            expect(reader.right, lessThanOrEqualTo(panel.left));
          }
          expect(reader.height, greaterThan(0));
          expect(reader.width, greaterThan(0));
          expect(tester.takeException(), isNull);
        }
        final before = tester.getRect(find.byKey(toolbarKey));
        await tester.drag(
          find.byKey(const ValueKey('toolbar-drag-handle')),
          const Offset(-130, -110),
        );
        await tester.pumpAndSettle();
        expect(
          tester.getRect(find.byKey(toolbarKey)).top,
          lessThan(before.top),
        );
        expect(interacting, false);
        expect(saves, 1);
        final fraction = value.panelFraction;
        final divider = tester.getRect(
          find.byKey(const ValueKey('panel-divider')),
        );
        await tester.dragFrom(
          Offset(divider.left + 16, divider.center.dy),
          const Offset(0, -35),
        );
        await tester.pumpAndSettle();
        expect(value.panelFraction, greaterThan(fraction));
        expect(saves, 2);
        await tester.binding.setSurfaceSize(Size(size.height, size.width));
        await tester.pumpAndSettle();
        final toolbar = tester.getRect(find.byKey(toolbarKey));
        expect(toolbar.left, greaterThanOrEqualTo(0));
        expect(toolbar.right, lessThanOrEqualTo(size.height));
        expect(toolbar.bottom, lessThanOrEqualTo(size.width));
        expect(tester.takeException(), isNull);
      },
      variant: TargetPlatformVariant({
        TargetPlatform.android,
        TargetPlatform.windows,
      }),
    );
    testWidgets(
      'interaction settings validate delay and fit keyboard at $size',
      (tester) async {
        await tester.binding.setSurfaceSize(size);
        addTearDown(() => tester.binding.setSurfaceSize(null));
        await tester.pumpWidget(
          const MaterialApp(
            home: ReaderInteractionSettings(initial: ReaderExperience()),
          ),
        );
        final delay = find.byKey(const ValueKey('auto-delay'));
        await tester.scrollUntilVisible(
          delay,
          120,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.pumpAndSettle();
        await tester.enterText(delay, '0');
        tester.view.viewInsets = const FakeViewPadding(bottom: 160);
        addTearDown(tester.view.resetViewInsets);
        await tester.pumpAndSettle();
        await tester.scrollUntilVisible(
          find.text('保存本书交互设置'),
          120,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('保存本书交互设置'));
        await tester.pumpAndSettle();
        expect(find.text('停留时间须为 5–300 秒，请检查输入。'), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
      variant: TargetPlatformVariant({
        TargetPlatform.android,
        TargetPlatform.windows,
      }),
    );
  }
  testWidgets(
    'occluded graphemes never enter visible ranges or automatic source',
    (tester) async {
      final key = GlobalKey<EpubSurfaceState>();
      const body =
          'The silver fox crossed the bridge.\n\nThe traveller read a letter.\n\n';
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: EpubSurface(
              key: key,
              window: ReadingWindow(1, [const TextBlock(0, 0, body)]),
              fontSize: 20,
              onSelection: (_) {},
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final viewport = tester.getRect(find.byType(EpubSurface));
      expect(
        coversRange(
          key.currentState!.visibleRanges(viewport),
          const SourceRange(0, 1),
        ),
        true,
      );
      final point = key.currentState!.pointForSource(0)!;
      final occlusion = Rect.fromLTWH(point.dx, point.dy, 60, 30);
      final ranges = key.currentState!.visibleRanges(
        viewport,
        occlusions: [occlusion],
      );
      expect(coversRange(ranges, const SourceRange(0, 1)), false);
      expect(ranges, isNotEmpty);
    },
  );
}
