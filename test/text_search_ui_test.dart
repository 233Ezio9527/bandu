import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/text_search.dart';
import 'package:bandu_reader/ui/text_search_page.dart';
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
      'literal search supports keyboard, paging and source jump at $size',
      (tester) async {
        await tester.binding.setSurfaceSize(size);
        addTearDown(() => tester.binding.setSurfaceSize(null));
        final cursors = <int>[];
        SourceSelection? jumped;
        await tester.pumpWidget(
          MaterialApp(
            home: TextSearchView(
              strict: true,
              search: (query, after, sensitive, cancelled, progress) async {
                expect(query, 'fox');
                cursors.add(after);
                progress(10, 10);
                return TextSearchPage([
                  const TextSearchHit(
                    2,
                    5,
                    SourceSelection(1, 0, 7, 'a fox b'),
                  ),
                ], after == 0 ? 5 : null);
              },
              onJump: (s) => jumped = s,
            ),
          ),
        );
        final input = find.byKey(const ValueKey('book-search-query'));
        await tester.enterText(input, 'fox');
        tester.view.viewInsets = const FakeViewPadding(bottom: 160);
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        tester.view.resetViewInsets();
        await tester.pumpAndSettle();
        await tester.tap(find.text('查找'));
        await tester.pumpAndSettle();
        expect(find.text('a fox b'), findsOneWidget);
        await tester.scrollUntilVisible(
          find.text('下一批匹配'),
          120,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('下一批匹配'));
        await tester.pumpAndSettle();
        expect(cursors, [0, 5]);
        await tester.ensureVisible(find.text('a fox b'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('a fox b'));
        expect(jumped!.text, 'fox');
        expect(jumped!.start, 2);
        expect(jumped!.end, 5);
        expect(tester.takeException(), isNull);
      },
      variant: TargetPlatformVariant({
        TargetPlatform.android,
        TargetPlatform.windows,
      }),
    );
  }
}
