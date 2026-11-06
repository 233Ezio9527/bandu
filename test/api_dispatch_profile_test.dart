import 'dart:async';

import 'package:bandu_reader/ai/chat_client.dart';
import 'package:bandu_reader/ai/dispatch_profile.dart';
import 'package:bandu_reader/ai/key_vault.dart';
import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/pricing.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/ai/session.dart';
import 'package:bandu_reader/ai/task_prompts.dart';
import 'package:bandu_reader/ai/task_routes.dart';
import 'package:bandu_reader/ai/work_coordinator.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/ideas/repository.dart';
import 'package:bandu_reader/ideas/session.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

const _primary = ApiProfile(
  id: 'primary',
  name: '本地模拟',
  baseUrl: 'https://first.invalid',
  model: 'frozen-model',
  retries: 0,
);
const _other = ApiProfile(
  id: 'other',
  name: '另一模拟',
  baseUrl: 'https://second.invalid',
  model: 'other-model',
  retries: 0,
);
const _settings = CompanionSettings(
  profileId: 'primary',
  strict: false,
  recall: false,
);

class _Vault implements KeyVault, CredentialVersionedVault {
  _Vault({this.delayed = false});
  final bool delayed;
  int revision = 0;
  @override
  Future<Object> credentialVersion(String id) async => revision;
  final entered = Completer<void>(), release = Completer<void>();
  @override
  Future<String?> read(String id) async {
    if (!entered.isCompleted) entered.complete();
    if (delayed) await release.future;
    return 'synthetic-cached-key';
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
    calls.add(messages);
    yield const ChatEvent(text: '合成回答', usage: 7, finish: 'stop');
  }
}

Future<void> _until(bool Function() ready) async {
  final watch = Stopwatch()..start();
  while (!ready()) {
    if (watch.elapsed > const Duration(seconds: 5)) {
      throw StateError('Local fixture did not reach its gate');
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

void main() {
  for (final kind in [
    'explanation',
    'wholeBookChat',
    'ideaDiscussion',
    'ideaSummary',
  ]) {
    final task = AiTask.values.firstWhere((t) => t.name == kind);
    for (final stage in ['key', 'coordinator']) {
      for (final change in [
        'delete',
        'endpoint',
        'model',
        'route',
        'secret',
        'credentialRef',
      ]) {
        test(
          '$kind rejects $change after its $stage await without a socket or usage; old snapshots stay intact',
          () async {
            final store = ReaderStore.forTest(NativeDatabase.memory());
            final ai = AiRepository(store),
                notes = IdeaRepository(store),
                coordinator = AiWorkCoordinator();
            final vault = _Vault(delayed: stage == 'key');
            final calls = <List<Map<String, String>>>[];
            CompanionSession? companion;
            IdeaSession? ideas;
            AiWorkLease? active;
            try {
              final book = await store.addBook('离线接口竞态', '/synthetic.txt');
              await store.addBlocks(book, [const TextBlock(0, 0, '独立的合成原文。')]);
              await store.setState(book, 'ready');
              await ai.saveProfile(_primary);
              await ai.saveProfile(_other);
              await ai.saveSettings(book, _settings);
              final source = await store.selection(book, 0, 4);
              final old = await ai.create(source, _primary, _settings);
              await ai.save(
                old.update(content: '不能被覆盖的旧回答', status: 'complete'),
              );
              if (stage == 'coordinator') {
                active = await coordinator.acquire(background: true);
              }
              late Future<void> running;
              if (kind.startsWith('idea')) {
                final note = await notes.add(book, '自己的合成猜想', []);
                ideas = IdeaSession(
                  notes,
                  ai,
                  vault,
                  checkSource: (_, _) async {},
                  scopeRevision: () => 0,
                  available: () => true,
                  coordinator: coordinator,
                  requestFactory: () => _Request(calls),
                );
                running = kind == 'ideaSummary'
                    ? ideas.summarize(book, [note.id])
                    : ideas.discuss(note);
              } else {
                companion = CompanionSession(
                  ai,
                  vault,
                  coordinator: coordinator,
                  requestFactory: () => _Request(calls),
                );
                running = kind == 'wholeBookChat'
                    ? companion.chat(source, '本次只讨论合成原文', _settings)
                    : companion.explain(source, _settings);
              }
              // Attach the error observer before releasing any asynchronous gate.
              final checked = stage == 'key'
                  ? expectLater(running, throwsStateError)
                  : running;
              await vault.entered.future;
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
                case 'credentialRef':
                  // A committed immutable slot pointer changes while the old
                  // slot and its version remain intact.
                  await ai.saveProfile(
                    ApiProfile.fromJson({
                      ..._primary.toJson(),
                      'credentialRef': 'synthetic_new_slot',
                    }),
                  );
                  expect(vault.revision, 0);
                case 'delete':
                  await ai.deleteProfile(_primary.id);
                case 'endpoint':
                  await ai.saveProfile(
                    ApiProfile.fromJson({
                      ..._primary.toJson(),
                      'baseUrl': 'https://edited.invalid',
                    }),
                  );
                case 'model':
                  await ai.saveProfile(
                    ApiProfile.fromJson({
                      ..._primary.toJson(),
                      'model': 'edited-model',
                    }),
                  );
                case 'route':
                  await ai.saveSettings(
                    book,
                    _settings.copyWith(
                      taskRoutes: {task: const AiTaskRoute(profileId: 'other')},
                    ),
                  );
              }
              if (stage == 'key') vault.release.complete();
              active?.release();
              await checked;
              expect(calls, isEmpty);
              expect((await store.usageTotals()).attempts, 0);
              expect((await ai.byId(old.id))!.content, '不能被覆盖的旧回答');
              expect((await ai.byId(old.id))!.profile.model, 'frozen-model');
              if (stage == 'coordinator') {
                expect(
                  kind.startsWith('idea')
                      ? ideas!.current!.status
                      : companion!.current!.status,
                  'failed',
                );
              }
            } finally {
              active?.release();
              if (!vault.release.isCompleted) vault.release.complete();
              companion?.dispose();
              ideas?.dispose();
              await store.close();
            }
          },
        );
      }
    }
  }
  test('effective inherited route and output limit changes reject captured profile; pricing-only keeps execution identity', () async {
    final store = ReaderStore.forTest(NativeDatabase.memory()),
        ai = AiRepository(store);
    try {
      final book = await store.addBook('继承接口', '/synthetic.txt');
      await ai.saveProfile(_primary);
      await ai.saveProfile(_other);
      await ai.saveSettings(
        book,
        _settings.copyWith(
          taskRoutes: {
            AiTask.analysis: const AiTaskRoute(profileId: 'primary'),
          },
        ),
      );
      await requireCurrentTaskProfile(ai, book, AiTask.ideaSummary, _primary);
      await ai.saveSettings(
        book,
        _settings.copyWith(
          taskRoutes: {AiTask.analysis: const AiTaskRoute(profileId: 'other')},
        ),
      );
      await expectLater(
        requireCurrentTaskProfile(ai, book, AiTask.ideaSummary, _primary),
        throwsStateError,
      );
      await ai.saveSettings(book, _settings);
      await ai.saveProfile(
        ApiProfile.fromJson({..._primary.toJson(), 'maxTokens': 128}),
      );
      await expectLater(
        requireCurrentTaskProfile(ai, book, AiTask.explanation, _primary),
        throwsStateError,
      );
      await ai.saveProfile(
        ApiProfile.fromJson({
          ..._primary.toJson(),
          'pricing': const ApiPricing(
            model: 'frozen-model',
            currency: 'CNY',
            inputMicroPerMillion: 100,
            outputMicroPerMillion: 200,
          ).toJson(),
        }),
      );
      await requireCurrentTaskProfile(ai, book, AiTask.explanation, _primary);
      await requireCurrentPoolProfile(ai, _primary);
      expect((await store.usageTotals()).attempts, 0);
    } finally {
      await store.close();
    }
  });
  test('idea system prompt includes the shared safety/instruction priority without moving user preference to system', () async {
    final store = ReaderStore.forTest(NativeDatabase.memory()),
        ai = AiRepository(store);
    IdeaSession? session;
    try {
      final book = await store.addBook('提示词层级', '/synthetic.txt');
      await ai.saveProfile(_primary);
      await ai.saveSettings(
        book,
        const CompanionSettings(
          profileId: 'primary',
          prompt: '共同偏好标记',
          taskPrompts: {AiTask.ideaDiscussion: '讨论偏好标记'},
        ),
      );
      final notes = IdeaRepository(store),
          note = await notes.add(book, '自己的合成想法', []);
      final calls = <List<Map<String, String>>>[];
      session = IdeaSession(
        notes,
        ai,
        _Vault(),
        checkSource: (_, _) async {},
        scopeRevision: () => 0,
        available: () => true,
        requestFactory: () => _Request(calls),
      );
      await session.discuss(note);
      expect(calls.single.first['content'], contains(taskPromptPriorityPolicy));
      expect(calls.single.first['content'], isNot(contains('讨论偏好标记')));
      expect(
        calls.single[1]['content'],
        allOf(contains('共同偏好标记'), contains('讨论偏好标记')),
      );
    } finally {
      session?.dispose();
      await store.close();
    }
  });
}
