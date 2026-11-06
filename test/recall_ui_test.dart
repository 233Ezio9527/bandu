import 'dart:async';

import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/ui/read_recall.dart';
import 'package:bandu_reader/ui/explanation_view.dart';
import 'package:bandu_reader/ai/models.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'reading_workflow_test.dart' show settleDatabase;

void main() {
  testWidgets(
    'background pauses a local search and resume does not apply or restart its results',
    (tester) async {
      final store = ReaderStore.forTest(NativeDatabase.memory());
      final book = await store.addBook('原创', '/a.txt');
      final ready = Completer<void>();
      bool Function()? cancelled;
      var searches = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: ReadRecallPage(
            store: store,
            bookId: book,
            position: 0,
            search: (_, cancel) async {
              cancelled = cancel;
              searches++;
              await ready.future;
              return [const SourceSelection(1, 0, 4, '原文片段')];
            },
            onJump: (_) {},
            onExplain: (_, _) {},
            onReadChanged: () {},
          ),
        ),
      );
      await settleDatabase(tester);
      await tester.enterText(find.byKey(const ValueKey('recall-query')), '林舟');
      await tester.tap(find.text('查找已读前文'));
      await tester.pump();
      expect(searches, 1);
      expect(cancelled!(), false);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      expect(cancelled!(), true);
      ready.complete();
      await tester.pumpAndSettle();
      expect(searches, 1);
      expect(find.text('AI 回顾这段'), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
      await store.close();
    },
  );
  for (final size in [
    const Size(393, 852),
    const Size(852, 393),
    const Size(800, 1280),
    const Size(1280, 800),
  ]) {
    testWidgets(
      'read recall, citations and management fit $size with keyboard',
      (tester) async {
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1;
        tester.view.viewInsets = FakeViewPadding(
          bottom: size.width < 900 ? 180 : 0,
        );
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
          tester.view.resetViewInsets();
        });
        final store = ReaderStore.forTest(NativeDatabase.memory());
        final book = await store.addBook('原创', '/a.txt');
        const text = '林舟把铜钥匙交给银狐。桥边起了雾。';
        await store.addBlocks(book, [const TextBlock(0, 0, text)]);
        final source = await store.selection(book, 0, 11);
        String? search, explainedQuery;
        SourceSelection? explained, jumped;
        var changes = 0;
        await tester.pumpWidget(
          MaterialApp(
            home: ReadRecallPage(
              store: store,
              bookId: book,
              position: 14,
              search: (query, cancelled) async {
                search = query;
                return [source];
              },
              onJump: (s) => jumped = s,
              onExplain: (s, query) {
                explained = s;
                explainedQuery = query;
              },
              onReadChanged: () => changes++,
            ),
          ),
        );
        await settleDatabase(tester);
        await tester.enterText(
          find.byKey(const ValueKey('recall-query')),
          '林舟',
        );
        await tester.scrollUntilVisible(
          find.text('查找已读前文'),
          120,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.tap(find.text('查找已读前文'));
        await tester.pumpAndSettle();
        expect(search, '林舟');
        final explain = find.text('AI 回顾这段');
        await tester.scrollUntilVisible(
          explain,
          120,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.pumpAndSettle();
        await tester.tap(explain);
        expect(explained?.text, source.text);
        expect(explainedQuery, '林舟');
        final jump = find.text('回到原文');
        await tester.scrollUntilVisible(
          jump,
          120,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.pumpAndSettle();
        await tester.tap(jump);
        expect(jumped?.start, source.start);
        final manager = find.text('已读范围管理');
        await tester.scrollUntilVisible(
          manager,
          120,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.tap(manager);
        await tester.pumpAndSettle();
        final mark = find.text('标记当前位置之前已读');
        await tester.scrollUntilVisible(
          mark,
          120,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.pumpAndSettle();
        await tester.tap(mark);
        await tester.pumpAndSettle();
        expect(find.text('确认之前的内容都已读过？'), findsOneWidget);
        await tester.tap(find.text('确认已读'));
        await settleDatabase(tester);
        expect(
          (await tester.runAsync(() => store.readStatistics(book)))!.units,
          14,
        );
        expect(changes, 1);
        final clear = find.text('清空本书已读范围');
        await tester.scrollUntilVisible(
          clear,
          120,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.pumpAndSettle();
        await tester.tap(clear);
        await tester.pumpAndSettle();
        await tester.tap(find.text('清空已读'));
        await settleDatabase(tester);
        expect(
          (await tester.runAsync(() => store.readStatistics(book)))!.units,
          0,
        );
        expect(changes, 2);
        expect(tester.takeException(), isNull);
        final value = AiExplanation(
          id: 1,
          source: source,
          profile: const ApiProfile(
            id: 'a',
            name: '测试',
            baseUrl: 'https://example.com',
            model: 'm',
          ),
          settings: const CompanionSettings(),
          created: DateTime.now(),
          recallSearched: true,
          recallSources: [source],
          content: '这是**回顾**，依据 R1。',
          status: 'complete',
        );
        jumped = null;
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SingleChildScrollView(
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: ExplanationView(
                    value: value,
                    onSource: (s) => jumped = s,
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        final references = find.text('本次附带 1 段已读资料 · 查看出处');
        await tester.scrollUntilVisible(
          references,
          120,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.tap(references);
        await tester.pumpAndSettle();
        final sourceButton = find.text('回到这段原文');
        await tester.scrollUntilVisible(
          sourceButton,
          120,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.pumpAndSettle();
        await tester.tap(sourceButton);
        expect(jumped?.text, source.text);
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
        await store.close();
      },
    );
  }
}
