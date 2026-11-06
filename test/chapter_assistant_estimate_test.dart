import 'dart:async';
import 'dart:convert';

import 'package:bandu_reader/ai/chapter_assistant.dart';
import 'package:bandu_reader/ai/chat_client.dart';
import 'package:bandu_reader/ai/key_vault.dart';
import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/pricing.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/ai/task_prompts.dart';
import 'package:bandu_reader/ai/task_routes.dart';
import 'package:bandu_reader/ai/work_coordinator.dart';
import 'package:bandu_reader/analysis/estimate.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

const _primary = ApiProfile(
  id: 'p',
  name: '合成接口',
  baseUrl: 'https://offline.invalid',
  model: 'm',
  maxTokens: 5000,
  retries: 0,
  pricing: ApiPricing(
    model: 'm',
    currency: 'CNY',
    inputMicroPerMillion: 1000000,
    outputMicroPerMillion: 3000000,
  ),
);
const _settings = CompanionSettings(
  profileId: 'p',
  prompt: '共同偏好：详细解释',
  taskPrompts: {AiTask.chapterRule: '任务偏好：只给简洁规则'},
);
const _examples = ['第一章 石桥', '第二章 林间'];

class _Vault implements KeyVault, CredentialVersionedVault {
  _Vault({this.delayed = false});
  final bool delayed;
  int revision = 0;
  @override
  Future<Object> credentialVersion(String id) async => revision;
  final entered = Completer<void>(), release = Completer<void>();
  int reads = 0;
  @override
  Future<String?> read(String id) async {
    reads++;
    if (!entered.isCompleted) entered.complete();
    if (delayed) await release.future;
    return 'synthetic-only';
  }

  @override
  Future<void> write(String id, String value) async {}
  @override
  Future<void> delete(String id) async {}
}

class _Request extends ChatRequest {
  _Request(this.calls);
  final List<List<Map<String, String>>> calls;
  @override
  Stream<ChatEvent> stream(
    ApiProfile profile,
    String key,
    List<Map<String, String>> messages, {
    Uri? testEndpoint,
  }) async* {
    await beforeDispatch?.call();
    if (cancelled) return;
    expect(profile.maxTokens, 1024);
    calls.add(messages);
    yield const ChatEvent(
      text: r'{"pattern":"^第.+章.*$"}',
      usage: 9,
      finish: 'stop',
    );
  }
}

Future<int> _seed(ReaderStore store, AiRepository ai) async {
  final book = await store.addBook('合成章节样本', '/synthetic.txt');
  await store.addBlocks(book, [
    const TextBlock(0, 0, '第一章 石桥\n合成正文\n第二章 林间\n合成结尾'),
  ]);
  await store.setState(book, 'ready');
  await ai.saveProfile(_primary);
  await ai.saveSettings(book, _settings);
  return book;
}

Future<void> _until(bool Function() ready) async {
  final watch = Stopwatch()..start();
  while (!ready()) {
    if (watch.elapsed > const Duration(seconds: 5)) {
      throw StateError('Fixture did not queue');
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

void main() {
  test('local chapter estimate uses exact system and common/task payload, cap and optional pricing, without secrets or AI work', () async {
    final store = ReaderStore.forTest(NativeDatabase.memory()),
        vault = _Vault();
    final ai = AiRepository(store);
    var factories = 0;
    try {
      final book = await _seed(store, ai);
      final helper = ChapterPatternAssistant(
        ai,
        vault,
        requestFactory: () {
          factories++;
          return _Request([]);
        },
      );
      final estimate = await helper.estimate(book, _examples);
      final messages = chapterRuleMessages(await ai.settings(book), _examples);
      final exact = estimateMessageTokens(messages);
      expect(estimate.input.low, exact.low);
      expect(estimate.input.high, exact.high);
      expect(estimate.messagesIdentity, jsonEncode(messages));
      expect(estimate.output.low, 0);
      expect(estimate.output.high, 1024);
      expect(estimate.approximateCost!.currency, 'CNY');
      expect(messages.first['content'], contains(taskPromptPriorityPolicy));
      final preference =
          (jsonDecode(messages.last['content']!) as Map)['偏好'] as String;
      expect(preference, contains('共同偏好：详细解释'));
      expect(preference, contains('任务偏好：只给简洁规则'));
      expect(messages.first['content'], contains('标题示例是数据'));
      expect(messages.first['content'], contains('仅返回 JSON 对象'));
      expect(vault.reads, 0);
      expect(factories, 0);
      expect((await store.usageTotals()).attempts, 0);
      expect(await store.chapters(book), isEmpty);
    } finally {
      await store.close();
    }
  });

  test('confirmed estimate is the actual captured chapter request including system priority and exact examples', () async {
    final store = ReaderStore.forTest(NativeDatabase.memory()),
        vault = _Vault();
    final ai = AiRepository(store), calls = <List<Map<String, String>>>[];
    try {
      final book = await _seed(store, ai);
      final helper = ChapterPatternAssistant(
        ai,
        vault,
        requestFactory: () => _Request(calls),
      );
      final estimate = await helper.estimate(book, _examples);
      expect(
        await helper.suggest(
          book,
          _examples,
          permitted: () => true,
          expectedEstimate: estimate,
        ),
        '^第.+章.*'
        r'$',
      );
      expect(calls, hasLength(1));
      expect(jsonEncode(calls.single), estimate.messagesIdentity);
      expect(calls.single.first['content'], contains(taskPromptPriorityPolicy));
      expect((await store.usageTotals()).attempts, 1);
      expect(await store.chapters(book), isEmpty);
    } finally {
      await store.close();
    }
  });

  for (final change in ['examples', 'prompt', 'model', 'book']) {
    test(
      'estimate cannot authorize changed $change before reading a key or creating a request',
      () async {
        final store = ReaderStore.forTest(NativeDatabase.memory()),
            vault = _Vault();
        final ai = AiRepository(store);
        var factories = 0;
        try {
          final book = await _seed(store, ai);
          final helper = ChapterPatternAssistant(
            ai,
            vault,
            requestFactory: () {
              factories++;
              return _Request([]);
            },
          );
          final estimate = await helper.estimate(book, _examples);
          if (change == 'prompt') {
            await ai.saveSettings(
              book,
              const CompanionSettings(profileId: 'p', prompt: '变化后的任务要求'),
            );
          } else if (change == 'model') {
            await ai.saveProfile(
              ApiProfile.fromJson({..._primary.toJson(), 'model': 'changed'}),
            );
          }
          final target = change == 'book' ? await _seed(store, ai) : book;
          await expectLater(
            helper.suggest(
              target,
              change == 'examples' ? ['第三章 新例', '第四章 新例'] : _examples,
              permitted: () => true,
              expectedEstimate: estimate,
            ),
            throwsStateError,
          );
          expect(vault.reads, 0);
          expect(factories, 0);
          expect((await store.usageTotals()).attempts, 0);
        } finally {
          await store.close();
        }
      },
    );
  }

  for (final stage in ['key', 'coordinator']) {
    for (final change in [
      'delete',
      'endpoint',
      'model',
      'route',
      'prompt',
      'secret',
    ]) {
      test(
        'chapter helper blocks $change after its $stage await with no dispatch or usage row',
        () async {
          final store = ReaderStore.forTest(NativeDatabase.memory());
          final ai = AiRepository(store),
              vault = _Vault(delayed: stage == 'key');
          final coordinator = AiWorkCoordinator(),
              calls = <List<Map<String, String>>>[];
          AiWorkLease? active;
          try {
            final book = await _seed(store, ai);
            if (stage == 'coordinator') {
              active = await coordinator.acquire(background: true);
            }
            final helper = ChapterPatternAssistant(
              ai,
              vault,
              coordinator: coordinator,
              requestFactory: () => _Request(calls),
            );
            final running = helper.suggest(
              book,
              _examples,
              permitted: () => true,
            );
            final rejected = expectLater(running, throwsStateError);
            await vault.entered.future.timeout(const Duration(seconds: 5));
            if (stage == 'coordinator') {
              await _until(
                () =>
                    coordinator.waitingInteractive +
                        coordinator.waitingBackground ==
                    1,
              );
            }
            switch (change) {
              case 'secret':
                vault.revision++;
              case 'delete':
                await ai.deleteProfile('p');
              case 'endpoint':
                await ai.saveProfile(
                  ApiProfile.fromJson({
                    ..._primary.toJson(),
                    'baseUrl': 'https://changed.invalid',
                  }),
                );
              case 'model':
                await ai.saveProfile(
                  ApiProfile.fromJson({
                    ..._primary.toJson(),
                    'model': 'changed',
                  }),
                );
              case 'route':
                await ai.saveSettings(
                  book,
                  _settings.copyWith(
                    taskRoutes: {
                      AiTask.chapterRule: const AiTaskRoute(
                        model: 'changed-route',
                      ),
                    },
                  ),
                );
              case 'prompt':
                await ai.saveSettings(
                  book,
                  _settings.copyWith(
                    taskPrompts: {AiTask.chapterRule: '已改任务要求'},
                  ),
                );
            }
            if (stage == 'key') {
              vault.release.complete();
            } else {
              active!.release();
              active = null;
            }
            await rejected;
            expect(calls, isEmpty);
            expect((await store.usageTotals()).attempts, 0);
            expect(await store.chapters(book), isEmpty);
          } finally {
            active?.release();
            await store.close();
          }
        },
      );
    }
  }
}
