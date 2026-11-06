import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/task_routes.dart';
import 'package:bandu_reader/ui/task_routes_page.dart';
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
      'task API/model draft fits keyboard at $size and preserves reserved task',
      (tester) async {
        await tester.binding.setSurfaceSize(size);
        addTearDown(() => tester.binding.setSurfaceSize(null));
        Map<AiTask, AiTaskRoute>? result;
        const profiles = [
          ApiProfile(
            id: 'main',
            name: '主接口',
            baseUrl: 'https://example.com/v1',
            model: 'base',
          ),
        ];
        await tester.pumpWidget(
          MaterialApp(
            builder: (context, child) => MediaQuery(
              data: MediaQuery.of(context)
                  .copyWith(viewInsets: const EdgeInsets.only(bottom: 240)),
              child: child!,
            ),
            home: Builder(
              builder: (context) => Scaffold(
                body: TextButton(
                  child: const Text('打开'),
                  onPressed: () async {
                    result = await Navigator.push<Map<AiTask, AiTaskRoute>>(
                      context,
                      MaterialPageRoute(
                        builder: (_) => const TaskRoutesPage(
                          profiles: profiles,
                          mainProfileId: 'main',
                          routes: {
                            AiTask.analysis: AiTaskRoute(model: 'reserved'),
                          },
                        ),
                      ),
                    );
                  },
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('打开'));
        await tester.pumpAndSettle();
        final model = find.byKey(const ValueKey('task-model-explanation'));
        await tester.scrollUntilVisible(
          model,
          180,
          scrollable: find
              .descendant(
                of: find.byType(ListView),
                matching: find.byType(Scrollable),
              )
              .first,
        );
        await tester.ensureVisible(model);
        await tester.enterText(model, 'chosen-model');
        await tester.pump();
        await tester.tap(find.text('保存'));
        await tester.pumpAndSettle();
        expect(
          result![AiTask.explanation],
          const AiTaskRoute(model: 'chosen-model'),
        );
        expect(result![AiTask.analysis], const AiTaskRoute(model: 'reserved'));
        expect(result!.length, 2);
        expect(tester.takeException(), isNull);
      },
    );
  }
  testWidgets(
    'missing API is shown explicitly and reset restores inheritance',
    (tester) async {
      Map<AiTask, AiTaskRoute>? result;
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                child: const Text('打开'),
                onPressed: () async {
                  result = await Navigator.push<Map<AiTask, AiTaskRoute>>(
                    context,
                    MaterialPageRoute(
                      builder: (_) => const TaskRoutesPage(
                        profiles: [],
                        mainProfileId: null,
                        routes: {
                          AiTask.explanation: AiTaskRoute(
                            profileId: 'removed',
                            model: 'old',
                          ),
                        },
                      ),
                    ),
                  );
                },
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('打开'));
      await tester.pumpAndSettle();
      expect(find.text('接口已移除，请重新选择'), findsWidgets);
      await tester.tap(find.text('全部沿用本书'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('保存'));
      await tester.pumpAndSettle();
      expect(result, isEmpty);
      expect(tester.takeException(), isNull);
    },
  );
}
