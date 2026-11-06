import 'package:bandu_reader/data/reading_options.dart';
import 'package:bandu_reader/ui/reading_preferences.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  for (final size in [
    const Size(393, 852),
    const Size(852, 393),
    const Size(800, 1280),
    const Size(1280, 800),
  ]) {
    testWidgets(
      'reading font and layout choices fit $size and return explicit saved options',
      (tester) async {
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });
        ReadingOptions? result;
        await tester.pumpWidget(
          MaterialApp(
            home: Builder(
              builder: (context) => Scaffold(
                body: TextButton(
                  onPressed: () async {
                    result = await Navigator.push<ReadingOptions>(
                      context,
                      MaterialPageRoute(
                        builder: (_) => const ReadingPreferencesPage(
                          initial: ReadingOptions(),
                          fontSize: 20,
                        ),
                      ),
                    );
                  },
                  child: const Text('打开排版'),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('打开排版'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('清晰黑体 / 系统无衬线'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('宋体 / 系统衬线').last);
        await tester.pumpAndSettle();
        final scroll = find
            .descendant(
              of: find.byType(ListView),
              matching: find.byType(Scrollable),
            )
            .first;
        final first = find.byKey(const ValueKey('reading-slider-行距倍数'));
        await tester.scrollUntilVisible(first, 150, scrollable: scroll);
        await tester.ensureVisible(first);
        await tester.pumpAndSettle();
        final rect = tester.getRect(first);
        await tester.tapAt(Offset(rect.left + rect.width * .8, rect.center.dy));
        await tester.pumpAndSettle();
        await tester.scrollUntilVisible(
          find.text('左右边距：24.0'),
          150,
          scrollable: scroll,
        );
        await tester.pumpAndSettle();
        final margin = find.byType(Slider).last;
        await tester.ensureVisible(margin);
        await tester.pumpAndSettle();
        final edge = tester.getRect(margin);
        await tester.tapAt(
          Offset(edge.left + edge.width * .85, edge.center.dy),
        );
        await tester.pumpAndSettle();
        final save = find.byKey(const ValueKey('save-reading-options'));
        await tester.scrollUntilVisible(save, 150, scrollable: scroll);
        await tester.pumpAndSettle();
        await tester.ensureVisible(save);
        await tester.pumpAndSettle();
        await tester.tap(save);
        await tester.pumpAndSettle();
        expect(result, isNotNull);
        expect(result!.font, 'serif');
        expect(result!.lineHeight, greaterThan(1.8));
        expect(result!.margin, greaterThan(24));
        expect(tester.takeException(), isNull);
      },
      variant: const TargetPlatformVariant({
        TargetPlatform.windows,
        TargetPlatform.android,
      }),
    );
  }
}
