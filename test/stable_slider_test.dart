import 'package:bandu_reader/ui/stable_slider.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets(
    'pushed scrolling slider preserves keyboard and screen-reader adjustment',
    (tester) async {
      final handle = tester.ensureSemantics(), focus = FocusNode();
      var value = .5;
      try {
        await tester.pumpWidget(
          MaterialApp(
            home: Builder(
              builder: (context) => Scaffold(
                body: TextButton(
                  onPressed: () => Navigator.push<void>(
                    context,
                    MaterialPageRoute(
                      builder: (_) => StatefulBuilder(
                        builder: (context, update) => Scaffold(
                          appBar: AppBar(title: const Text('滑块检查')),
                          body: ListView(
                            children: [
                              StableSlider(
                                child: Slider(
                                  key: const ValueKey('accessible-slider'),
                                  focusNode: focus,
                                  value: value,
                                  min: 0,
                                  max: 1,
                                  divisions: 10,
                                  label: '${(value * 100).round()}%',
                                  onChanged: (next) =>
                                      update(() => value = next),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                  child: const Text('打开设置'),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('打开设置'));
        await tester.pumpAndSettle();
        expect(tester.getSize(find.byType(StableSlider)).height, lessThan(100));
        focus.requestFocus();
        await tester.pumpAndSettle();
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
        await tester.pumpAndSettle();
        expect(value, closeTo(.6, .001));
        SemanticsNode? sliderNode;
        void findSlider(SemanticsNode node) {
          if (node.getSemanticsData().flagsCollection.isSlider) {
            sliderNode = node;
          }
          node.visitChildren((child) {
            findSlider(child);
            return true;
          });
        }

        var root = tester.getSemantics(
          find.byKey(const ValueKey('accessible-slider')),
        );
        while (root.parent != null) {
          root = root.parent!;
        }
        findSlider(root);
        expect(sliderNode, isNotNull);
        final semantics = sliderNode!.getSemanticsData();
        expect(semantics.flagsCollection.isSlider, true);
        expect(semantics.hasAction(SemanticsAction.increase), true);
        expect(semantics.hasAction(SemanticsAction.decrease), true);
        sliderNode!.owner!.performAction(
          sliderNode!.id,
          SemanticsAction.increase,
        );
        await tester.pumpAndSettle();
        expect(value, closeTo(.7, .001));
        await tester.pageBack();
        await tester.pumpAndSettle();
        expect(find.text('打开设置'), findsOneWidget);
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
        focus.dispose();
        handle.dispose();
      }
    },
    variant: const TargetPlatformVariant({
      TargetPlatform.windows,
      TargetPlatform.android,
    }),
  );
}
