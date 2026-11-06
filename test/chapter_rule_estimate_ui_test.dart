import 'dart:async';
import 'dart:io';

import 'package:bandu_reader/ai/chapter_assistant.dart';
import 'package:bandu_reader/ai/chat_client.dart';
import 'package:bandu_reader/ai/key_vault.dart';
import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/ai/task_prompts.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/core/chapter_pattern.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/shelf_repository.dart';
import 'package:bandu_reader/ui/chapter_rules_page.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

class _Vault implements KeyVault {
  int reads = 0;
  @override
  Future<String?> read(String id) async {
    reads++;
    return 'synthetic-only';
  }

  @override
  Future<void> write(String id, String value) async {}
  @override
  Future<void> delete(String id) async {}
}

class _Request extends ChatRequest {
  _Request(this.sent);
  final List<List<Map<String, String>>> sent;
  @override
  Stream<ChatEvent> stream(
    ApiProfile profile,
    String key,
    List<Map<String, String>> messages, {
    Uri? testEndpoint,
  }) async* {
    await beforeDispatch?.call();
    if (cancelled) return;
    sent.add(messages);
    yield const ChatEvent(
      text: r'{"pattern":"^第.+章.*$"}',
      usage: 11,
      finish: 'stop',
    );
  }
}

Future<void> _waitFor(WidgetTester tester, Finder finder) async {
  for (var i = 0; i < 100; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 10)),
    );
    await tester.pump(const Duration(milliseconds: 20));
    if (finder.evaluate().isNotEmpty) return;
  }
  throw StateError('Expected local UI state did not appear');
}

Future<void> _reveal(WidgetTester tester, Finder finder) async {
  if (finder.evaluate().isEmpty) {
    await tester.drag(find.byType(ListView), const Offset(0, 2000));
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
      finder,
      120,
      scrollable: find
          .descendant(
            of: find.byType(ListView),
            matching: find.byType(Scrollable),
          )
          .first,
    );
  } else {
    await tester.ensureVisible(finder);
  }
  await tester.pumpAndSettle();
}

void main() {
  for (final size in [const Size(320, 568), const Size(852, 393)]) {
    testWidgets(
      'chapter estimate cancel at $size never reads a key or sends; confirm retains draft-only rule',
      (tester) async {
        await tester.binding.setSurfaceSize(size);
        addTearDown(() => tester.binding.setSurfaceSize(null));
        final store = ReaderStore.forTest(NativeDatabase.memory());
        final ai = AiRepository(store),
            shelf = ShelfRepository(store, Directory.systemTemp);
        final vault = _Vault(), sent = <List<Map<String, String>>>[];
        try {
          final bookId = await store.addBook('本地章节示例', '/synthetic.txt');
          await store.addBlocks(bookId, [
            const TextBlock(0, 0, '第一章 石桥\n正文\n第二章 林间\n正文'),
          ]);
          await store.setState(bookId, 'ready');
          await ai.saveProfile(
            const ApiProfile(
              id: 'p',
              name: '离线模型',
              baseUrl: 'https://offline.invalid',
              model: 'm',
              retries: 0,
            ),
          );
          await ai.saveSettings(
            bookId,
            const CompanionSettings(profileId: 'p'),
          );
          await shelf.saveChapterPreferences(
            bookId,
            const ChapterRulePreferences(examples: ['第一章 石桥', '第二章 林间']),
          );
          final helper = ChapterPatternAssistant(
            ai,
            vault,
            requestFactory: () => _Request(sent),
          );
          await tester.pumpWidget(
            MaterialApp(
              home: ChapterRulesPage(
                store: store,
                repository: shelf,
                book: (await store.books()).single,
                estimatePattern: (examples) =>
                    helper.estimate(bookId, examples),
                suggestPattern: (examples, estimate) {
                  expect(estimate, isNotNull);
                  return helper.suggest(
                    bookId,
                    examples,
                    permitted: () => true,
                    expectedEstimate: estimate,
                  );
                },
              ),
            ),
          );
          final aiButton = find.text('AI 辅助生成正则');
          await _waitFor(tester, aiButton);
          await _reveal(tester, aiButton);
          await tester.tap(aiButton);
          await _waitFor(
            tester,
            find.byKey(const ValueKey('chapter-ai-estimate')),
          );
          expect(find.text('未填写适用模型单价，无法估算费用。'), findsOneWidget);
          expect(vault.reads, 0);
          expect(sent, isEmpty);
          expect((await store.usageTotals()).attempts, 0);
          expect(tester.takeException(), isNull);
          await tester.tap(find.widgetWithText(TextButton, '取消'));
          await tester.pumpAndSettle();
          expect(find.text('确认章节辅助用量'), findsNothing);
          expect(vault.reads, 0);
          expect(sent, isEmpty);
          expect(await store.chapters(bookId), isEmpty);

          await _reveal(tester, aiButton);
          await tester.tap(aiButton);
          await _waitFor(
            tester,
            find.byKey(const ValueKey('chapter-ai-estimate')),
          );
          await tester.tap(find.text('确认并生成规则'));
          await tester.pumpAndSettle();
          await _reveal(tester, find.byKey(const ValueKey('chapter-pattern')));
          for (var i = 0; i < 100; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 10)),
            );
            await tester.pump(const Duration(milliseconds: 20));
            final field = find.byKey(const ValueKey('chapter-pattern'));
            if (field.evaluate().isNotEmpty &&
                tester.widget<TextField>(field).controller!.text == r'^第.+章.*$') {
              break;
            }
          }
          expect(sent, hasLength(1));
          expect(
            sent.single.first['content'],
            contains(taskPromptPriorityPolicy),
          );
          expect(vault.reads, 1);
          expect((await store.usageTotals()).attempts, 1);
          expect(await store.chapters(bookId), isEmpty);
          expect(
            (await shelf.chapterPreferences(bookId)).pattern,
            isNot(r'^第.+章.*$'),
          );
          expect(
            tester
                .widget<TextField>(
                  find.byKey(const ValueKey('chapter-pattern')),
                )
                .controller!
                .text,
            r'^第.+章.*$',
          );
          expect(tester.takeException(), isNull);
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          await store.close();
        }
      },
    );
  }

  testWidgets(
    'background during local estimate cannot later dispatch or overwrite rule draft',
    (tester) async {
      final store = ReaderStore.forTest(NativeDatabase.memory());
      final shelf = ShelfRepository(store, Directory.systemTemp);
      final gate = Completer<ChapterRuleEstimate>();
      var calls = 0;
      try {
        final bookId = await store.addBook('后台估算', '/synthetic.txt');
        await shelf.saveChapterPreferences(
          bookId,
          const ChapterRulePreferences(examples: ['第一章', '第二章']),
        );
        final ai = AiRepository(store);
        await ai.saveProfile(
          const ApiProfile(
            id: 'p',
            name: '离线',
            baseUrl: 'https://offline.invalid',
            model: 'm',
          ),
        );
        await ai.saveSettings(bookId, const CompanionSettings(profileId: 'p'));
        final helper = ChapterPatternAssistant(ai, _Vault());
        final estimate = await helper.estimate(bookId, ['第一章', '第二章']);
        await tester.pumpWidget(
          MaterialApp(
            home: ChapterRulesPage(
              store: store,
              repository: shelf,
              book: (await store.books()).single,
              estimatePattern: (_) => gate.future,
              suggestPattern: (_, _) async {
                calls++;
                return '^changed';
              },
            ),
          ),
        );
        await _waitFor(tester, find.text('AI 辅助生成正则'));
        await _reveal(tester, find.text('AI 辅助生成正则'));
        await tester.tap(find.text('AI 辅助生成正则'));
        await tester.pump();
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.inactive,
        );
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.inactive,
        );
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        gate.complete(estimate);
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('chapter-ai-estimate')), findsNothing);
        expect(calls, 0);
        expect((await store.usageTotals()).attempts, 0);
        expect(
          tester
              .widget<TextField>(find.byKey(const ValueKey('chapter-pattern')))
              .controller!
              .text,
          isNot('^changed'),
        );
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await store.close();
      }
    },
  );
}
