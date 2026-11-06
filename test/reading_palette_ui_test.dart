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
      'per-book custom colors and indent save at $size',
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
                          initial: ReadingOptions(hideUnreadTitles: true),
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
        final scroll = find
            .descendant(
              of: find.byType(ListView),
              matching: find.byType(Scrollable),
            )
            .first;
        Future<void> reveal(Finder target) async {
          await tester.scrollUntilVisible(target, 150, scrollable: scroll);
          await tester.ensureVisible(target);
          await tester.pumpAndSettle();
        }

        final indent = find.byKey(const ValueKey('reading-indent'));
        await reveal(indent);
        await tester.tap(indent);
        await tester.pumpAndSettle();
        await tester.tap(find.text('2 字宽').last);
        await tester.pumpAndSettle();
        final palette = find.byKey(const ValueKey('reading-palette'));
        await reveal(palette);
        await tester.tap(palette);
        await tester.pumpAndSettle();
        await tester.ensureVisible(find.text('自定义颜色').last);
        await tester.pumpAndSettle();
        await tester.tap(find.text('自定义颜色').last);
        await tester.pumpAndSettle();
        final foreground = find.byKey(const ValueKey('reading-foreground'));
        await reveal(foreground);
        await tester.enterText(foreground, '123');
        await tester.pumpAndSettle();
        expect(find.text('请输入六位颜色值'), findsOneWidget);
        await tester.enterText(foreground, 'ABCDEF');
        final background = find.byKey(const ValueKey('reading-background'));
        await reveal(background);
        await tester.enterText(background, '101820');
        await tester.pumpAndSettle();
        tester.testTextInput.hide();
        final save = find.byKey(const ValueKey('save-reading-options'));
        await reveal(save);
        await tester.tap(save);
        await tester.pumpAndSettle();
        expect(result, isNotNull);
        expect(result!.firstLineIndent, 2);
        expect(result!.foreground, 0xffabcdef);
        expect(result!.background, 0xff101820);
        expect(result!.hideUnreadTitles, true);
        expect(tester.takeException(), isNull);
      },
      variant: const TargetPlatformVariant({
        TargetPlatform.windows,
        TargetPlatform.android,
      }),
    );
  }
}
