import 'dart:async';

import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/ui/scoped_explanation.dart';
import 'package:bandu_reader/ui/explanation_compare.dart';
import 'package:bandu_reader/ui/explanation_view.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

AiExplanation record(
  int id, {
  String content = '旧答案机密',
  String question = '',
  String prompt = '',
}) => AiExplanation(
  id: id,
  source: const SourceSelection(1, 0, 4, '测试原文'),
  profile: ApiProfile(
    id: 'one',
    name: '接口$id',
    baseUrl: 'https://example.com',
    model: 'model-$id',
  ),
  settings: CompanionSettings(prompt: prompt),
  created: DateTime(2026, 10, 17, 10, id),
  status: 'complete',
  content: content,
  question: question,
);

void main() {
  testWidgets(
    'scope signal folds immediately, debounces queries and never reuses a late old permission',
    (tester) async {
      final scope = ValueNotifier<int>(0);
      addTearDown(scope.dispose);
      final old = Completer<bool>();
      var calls = 0, allowed = false;
      Future<bool> check(AiExplanation value) {
        calls++;
        if (calls == 1) {
          return old.future;
        }
        return Future.value(allowed);
      }

      Widget app(AiExplanation value) => MaterialApp(
        home: Scaffold(
          body: ScopedExplanation(
            value: value,
            scopeKey: 0,
            scopeChanges: scope,
            check: check,
            child: Text(value.content),
          ),
        ),
      );
      await tester.pumpWidget(app(record(1)));
      expect(find.text('旧答案机密'), findsNothing);
      for (var i = 0; i < 10; i++) {
        scope.value++;
        await tester.pump(const Duration(milliseconds: 10));
      }
      expect(calls, 1);
      await tester.pump(const Duration(milliseconds: 130));
      await tester.pump();
      expect(calls, 2);
      old.complete(true);
      await tester.pumpAndSettle();
      expect(find.text('旧答案机密'), findsNothing);
      await tester.tap(find.text('主动查看这条旧记录'));
      await tester.pump();
      expect(find.text('旧答案机密'), findsOneWidget);
      scope.value++;
      await tester.pump();
      expect(find.text('旧答案机密'), findsNothing);
      await tester.pumpAndSettle();
      allowed = true;
      scope.value++;
      await tester.pump(const Duration(milliseconds: 130));
      await tester.pumpAndSettle();
      expect(find.text('旧答案机密'), findsOneWidget);
      final before = calls;
      await tester.pumpWidget(app(record(1, content: '流式增加内容')));
      await tester.pumpAndSettle();
      expect(calls, before);
      expect(find.text('流式增加内容'), findsOneWidget);
    },
  );
  for (final platform in [TargetPlatform.windows, TargetPlatform.android]) {
    for (final size in [
      const Size(393, 852),
      const Size(852, 393),
      const Size(800, 1280),
      const Size(1280, 800),
    ]) {
      testWidgets(
        'comparison keeps protected questions and prompts folded, and fits $size / $platform',
        (tester) async {
          await tester.binding.setSurfaceSize(size);
          addTearDown(() => tester.binding.setSurfaceSize(null));
          final first = record(1, question: '旧追问机密', prompt: '旧提示词机密'),
              second = record(2, content: '新答案内容');
          await tester.pumpWidget(
            MaterialApp(
              theme: ThemeData(platform: platform),
              home: ExplanationComparison(
                first: first,
                second: second,
                scopeKey: 1,
                check: (value) async => value.id == 2,
              ),
            ),
          );
          await tester.pumpAndSettle();
          expect(find.text('版本 #1'), findsOneWidget);
          expect(find.textContaining('旧追问机密'), findsNothing);
          expect(find.textContaining('旧提示词机密'), findsNothing);
          expect(find.text('旧答案机密'), findsNothing);
          expect(
            find.byKey(
              ValueKey(
                size.width >= 900 ? 'comparison-columns' : 'comparison-stack',
              ),
            ),
            findsOneWidget,
          );
          if (size.width < 900) {
            await tester.scrollUntilVisible(
              find.text('主动查看这条旧记录'),
              120,
              scrollable: find.byType(Scrollable).first,
            );
          }
          await tester.tap(find.text('主动查看这条旧记录'));
          await tester.pumpAndSettle();
          if (size.width < 900) {
            await tester.scrollUntilVisible(
              find.textContaining('旧追问机密'),
              120,
              scrollable: find.byType(Scrollable).first,
            );
          }
          expect(find.textContaining('旧追问机密'), findsOneWidget);
          expect(tester.takeException(), isNull);
        },
      );
    }
  }
  testWidgets(
    'history compares selected versions across bounded keyset pages without mixing or discarding them',
    (tester) async {
      final store = ReaderStore.forTest(NativeDatabase.memory());
      final repo = AiRepository(store);
      final book = await store.addBook('比较', 'fixture.txt');
      await store.addBlocks(book, [const TextBlock(0, 0, '测试原文')]);
      final source = await store.selection(book, 0, 4);
      const profile = ApiProfile(
        id: 'one',
        name: '接口',
        baseUrl: 'https://example.com',
        model: 'model',
      );
      for (var i = 0; i < 21; i++) {
        final row = await repo.create(
          source,
          profile,
          const CompanionSettings(),
        );
        await repo.save(row.update(content: '版本正文$i', status: 'complete'));
      }
      await tester.pumpWidget(
        MaterialApp(
          home: ExplanationHistoryPage(
            repository: repo,
            bookId: book,
            onRegenerate: (_) {},
            scopeKey: 1,
            canDisplay: (_) async => true,
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byType(Checkbox).first);
      await tester.pump();
      await tester.scrollUntilVisible(find.text('较早的解释'), 500);
      await tester.tap(find.text('较早的解释'));
      await tester.pumpAndSettle();
      await tester.tap(find.byType(Checkbox).first);
      await tester.pump();
      await tester.tap(find.text('对比 2/2'));
      await tester.pumpAndSettle();
      expect(find.byType(ExplanationComparison), findsOneWidget);
      final comparison = tester.widget<ExplanationComparison>(
        find.byType(ExplanationComparison),
      );
      expect(comparison.first.id, 1);
      expect(comparison.second.id, 21);
      expect((await repo.byId(1))!.content, '版本正文0');
      expect((await repo.byId(21))!.content, '版本正文20');
      await tester.pumpWidget(const SizedBox.shrink());
      await store.close();
    },
  );
}
