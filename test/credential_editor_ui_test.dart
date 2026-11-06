import 'dart:async';

import 'package:bandu_reader/ai/chat_client.dart';
import 'package:bandu_reader/ai/key_vault.dart';
import 'package:bandu_reader/ai/model_list.dart';
import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/profile_commit.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/ai/work_coordinator.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/ui/api_pool.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'helpers/real_ui_wait.dart';
import 'helpers/reveal_control.dart';
import 'reading_workflow_test.dart' show closeTestStore, settleDatabase;

class _Vault implements KeyVault, CredentialVersionedVault {
  _Vault(this.delayed);
  final bool delayed;
  final entered = Completer<void>(), release = Completer<void>();
  final values = <String, String>{'p': 'synthetic-cached-key'};
  final revisions = <String, int>{};
  @override
  Future<Object> credentialVersion(String id) async => revisions[id] ?? 0;
  @override
  Future<String?> read(String id) async {
    final captured = values[id];
    if (!entered.isCompleted) entered.complete();
    if (delayed && id == 'p') await release.future;
    return captured;
  }

  @override
  Future<void> write(String id, String value) async {
    values[id] = value;
    revisions[id] = (revisions[id] ?? 0) + 1;
  }

  @override
  Future<void> delete(String id) async {
    values.remove(id);
    revisions[id] = (revisions[id] ?? 0) + 1;
  }
}

class _Transport extends ChatRequest {
  _Transport(this.sent);
  final VoidCallback sent;
  @override
  Stream<ChatEvent> stream(
    ApiProfile profile,
    String key,
    List<Map<String, String>> messages, {
    Uri? testEndpoint,
  }) async* {
    await beforeDispatch?.call();
    if (cancelled) return;
    sent();
    yield const ChatEvent(text: 'unexpected', usage: 4, finish: 'stop');
  }
}

class _Models extends ModelListRequest {
  _Models(this.sent);
  final VoidCallback sent;
  @override
  Future<List<AvailableModel>> fetch(
    ApiProfile profile,
    String key, {
    Uri? testEndpoint,
  }) async {
    sent();
    return const [AvailableModel('unexpected')];
  }
}

void main() {
  for (final change in ['in-place replacement', 'immutable slot rotation']) {
    for (final phase in ['model-key', 'probe-key', 'probe-queue']) {
      testWidgets(
        'API editor $phase rejects $change without generation or metadata dispatch',
        (tester) async {
          await tester.binding.setSurfaceSize(const Size(1280, 900));
          addTearDown(() => tester.binding.setSurfaceSize(null));
          final store = ReaderStore.forTest(NativeDatabase.memory());
          final ai = AiRepository(store), coordinator = AiWorkCoordinator();
          final vault = _Vault(phase != 'probe-queue');
          var metadataCalls = 0, generationCalls = 0;
          AiWorkLease? active;
          try {
            await ai.saveProfile(
              const ApiProfile(
                id: 'p',
                name: '合成凭据接口',
                baseUrl: 'https://offline.invalid',
                model: 'm',
                retries: 0,
              ),
            );
            await tester.pumpWidget(
              MaterialApp(
                home: ApiPoolPage(
                  repository: ai,
                  vault: vault,
                  coordinator: coordinator,
                  requestFactory: () => _Transport(() => generationCalls++),
                  modelsRequestFactory: () => _Models(() => metadataCalls++),
                ),
              ),
            );
            await settleDatabase(tester);
            await tester.tap(find.text('合成凭据接口'));
            await settleDatabase(tester);
            if (phase == 'probe-queue') {
              active = await tester.runAsync(
                () => coordinator.acquire(background: true),
              );
            }
            final action = phase == 'model-key'
                ? find.byKey(const ValueKey('fetch-api-models'))
                : find.text('测试流式连接 · 少量 token');
            await revealControl(tester, action);
            await tester.tap(action);
            await waitForRealUi(
              tester,
              () => phase == 'probe-queue'
                  ? coordinator.waitingInteractive == 1
                  : vault.entered.isCompleted,
            );
            if (change == 'in-place replacement') {
              await vault.write('p', 'synthetic-new-key');
            } else {
              final original = (await tester.runAsync(ai.profiles))!.single;
              ApiProfile? rotated;
              Object? mutationError;
              // Pump both test-clock and real SQLite events while the existing
              // drift connection publishes, before releasing the captured read.
              final mutation =
                  commitApiProfile(
                    ai,
                    vault,
                    original,
                    expected: original,
                    newKey: 'synthetic-new-key',
                  ).then<void>(
                    (profile) => rotated = profile,
                    onError: (Object error) => mutationError = error,
                  );
              await waitForRealUi(
                tester,
                () => rotated != null || mutationError != null,
                reason: 'Synthetic COW rotation did not finish',
              );
              await mutation;
              expect(mutationError, isNull);
              expect(rotated!.credentialStorageId, isNot('p'));
              expect(vault.values['p'], 'synthetic-cached-key');
              // Retaining the old encrypted slot must not make the stale
              // editor eligible to send it after the profile pointer changed.
              expect(await vault.credentialVersion('p'), 0);
            }
            if (phase == 'probe-queue') {
              active!.release();
              active = null;
            } else {
              vault.release.complete();
            }
            await waitForRealUi(
              tester,
              () => find
                  .textContaining(
                    change == 'in-place replacement' ? '密钥已变化' : '配置已变化',
                  )
                  .evaluate()
                  .isNotEmpty,
            );
            await tester.runAsync(() async {
              expect((await store.usageTotals()).attempts, 0);
              expect((await ai.profiles()).single.model, 'm');
            });
            expect(metadataCalls, 0);
            expect(generationCalls, 0);
            expect(tester.takeException(), isNull);
          } finally {
            active?.release();
            if (!vault.release.isCompleted) vault.release.complete();
            await tester.pumpWidget(const SizedBox.shrink());
            await closeTestStore(tester, store);
          }
        },
      );
    }
  }
}
