import 'dart:async';

import 'package:bandu_reader/ai/chat_client.dart';
import 'package:bandu_reader/ai/key_vault.dart';
import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/ai/session.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/ui/api_pool.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'helpers/real_ui_wait.dart';
import 'helpers/reveal_control.dart';
import 'reading_workflow_test.dart' show closeTestStore, settleDatabase;

const _oldKey = 'synthetic-old-endpoint-key';
const _newKey = 'synthetic-new-endpoint-key';
const _old = ApiProfile(
  id: 'commit',
  name: '离线 API 提交验证',
  baseUrl: 'https://old.invalid/v1',
  model: 'offline',
  retries: 0,
);
const _newUrl = 'https://new.invalid/v1';

class _ProfileFailureStore extends ReaderStore {
  _ProfileFailureStore() : super.forTest(NativeDatabase.memory());
  bool failProfileInsert = false;
  final failed = Completer<void>();
  @override
  Future<void> customStatement(String statement, [List<dynamic>? args]) async {
    if (failProfileInsert &&
        statement == 'INSERT OR REPLACE INTO api_profiles VALUES(?,?)') {
      if (!failed.isCompleted) failed.complete();
      throw StateError('Synthetic profile SQL commit failure');
    }
    await super.customStatement(statement, args);
  }
}

class _CommitVault implements KeyVault, CredentialVersionedVault {
  final values = <String, String>{_old.id: _oldKey};
  final revisions = <String, int>{};
  final writeEntered = Completer<void>(), releaseWrite = Completer<void>();
  bool holdAfterPublishingWrite = false;
  @override
  Future<Object> credentialVersion(String id) async => revisions[id] ?? 0;
  @override
  Future<String?> read(String id) async => values[id];
  @override
  Future<void> write(String id, String value) async {
    values[id] = value;
    revisions[id] = (revisions[id] ?? 0) + 1;
    if (!writeEntered.isCompleted) writeEntered.complete();
    if (holdAfterPublishingWrite) await releaseWrite.future;
  }

  @override
  Future<void> delete(String id) async {
    values.remove(id);
    revisions[id] = (revisions[id] ?? 0) + 1;
  }
}

typedef _Dispatch = ({String endpoint, String key});

/// Socket-free adapter: records only what the production dispatch guards allow.
class _OfflineRequest extends ChatRequest {
  _OfflineRequest(this.sent);
  final List<_Dispatch> sent;
  @override
  Stream<ChatEvent> stream(
    ApiProfile profile,
    String key,
    List<Map<String, String>> messages, {
    Uri? testEndpoint,
  }) async* {
    await beforeDispatch?.call();
    if (cancelled) return;
    sent.add((endpoint: profile.baseUrl, key: key));
    yield const ChatEvent(text: '本地合成回复', usage: 3, finish: 'stop');
  }
}

Finder _field(String label) => find.byWidgetPredicate(
  (widget) => widget is TextField && widget.decoration?.labelText == label,
);

void main() {
  WidgetController.hitTestWarningShouldBeFatal = true;
  for (final heldWrite in [false, true]) {
    testWidgets(
      heldWrite
          ? 'an in-flight API edit never dispatches its new key to the old endpoint'
          : 'failed API configuration save keeps the old endpoint and key paired',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(1280, 900));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        final store = _ProfileFailureStore();
        final ai = AiRepository(store), vault = _CommitVault();
        final dispatched = <_Dispatch>[];
        CompanionSession? session;
        Future<void>? duringSave;
        Object? duringError;
        late int book;
        try {
          await tester.runAsync(() async {
            book = await store.addBook('提交一致性合成书', '/synthetic.txt');
            await store.addBlocks(book, [
              const TextBlock(0, 0, '合成原文，不涉及任何真实书籍。'),
            ]);
            await store.setState(book, 'ready');
            await ai.saveProfile(_old);
            await ai.saveSettings(
              book,
              const CompanionSettings(
                profileId: 'commit',
                strict: false,
                recall: false,
              ),
            );
          });
          await tester.pumpWidget(
            MaterialApp(
              home: ApiPoolPage(repository: ai, vault: vault),
            ),
          );
          await settleDatabase(tester);
          await tester.tap(find.text(_old.name));
          await settleDatabase(tester);
          await tester.enterText(_field('API 地址 · HTTPS'), _newUrl);
          await tester.enterText(_field('API 密钥 · 留空保留原密钥'), _newKey);
          FocusManager.instance.primaryFocus?.unfocus();
          final save = find.widgetWithText(FilledButton, '保存接口');
          await revealControl(tester, save);
          vault.holdAfterPublishingWrite = heldWrite;
          store.failProfileInsert = true;
          await tester.tap(save);
          await waitForRealUi(tester, () => vault.writeEntered.isCompleted);

          if (heldWrite) {
            session = CompanionSession(
              AiRepository(store),
              vault,
              requestFactory: () => _OfflineRequest(dispatched),
            );
            final source = await tester.runAsync(
              () => store.selection(book, 0, 6),
            );
            duringSave = session
                .explain(
                  source!,
                  const CompanionSettings(
                    profileId: 'commit',
                    strict: false,
                    recall: false,
                  ),
                )
                .catchError((Object error) {
                  duringError = error;
                });
            // The operation remains held. Give actual SQLite responses and
            // dispatch guards an observation window, allowing a correct future
            // implementation either to refuse or to wait until commit settles.
            final elapsed = Stopwatch()..start();
            while (elapsed.elapsed < const Duration(milliseconds: 500)) {
              await tester.pump(const Duration(milliseconds: 50));
              await tester.runAsync(
                () => Future<void>.delayed(const Duration(milliseconds: 20)),
              );
              if (dispatched.isNotEmpty) break;
            }
            vault.releaseWrite.complete();
          }
          await waitForRealUi(tester, () => store.failed.isCompleted);
          await settleDatabase(tester);
          if (duringSave != null) {
            await tester.runAsync(() => duringSave!);
          }
          session?.dispose();
          session = CompanionSession(
            AiRepository(store),
            vault,
            requestFactory: () => _OfflineRequest(dispatched),
          );
          await tester.runAsync(() async {
            await session!.explain(
              await store.selection(book, 0, 6),
              const CompanionSettings(
                profileId: 'commit',
                strict: false,
                recall: false,
              ),
            );
            expect(
              (await AiRepository(store).profiles()).single.baseUrl,
              _old.baseUrl,
            );
          });
          expect(
            dispatched.where(
              (call) => call.endpoint == _old.baseUrl && call.key == _newKey,
            ),
            isEmpty,
            reason: 'A failed or incomplete endpoint edit must never pair its new credential with the previous host',
          );
          expect(await vault.read(_old.id), _oldKey);
          expect(dispatched.last.key, _oldKey);
          // duringError may be a deliberate safe refusal while a commit is held.
          expect(duringError is Error && duringError is! StateError, false);
          expect(tester.takeException(), isNull);
        } finally {
          if (!vault.releaseWrite.isCompleted) vault.releaseWrite.complete();
          if (duringSave != null) {
            await tester.runAsync(() => duringSave!.catchError((Object _) {}));
          }
          session?.dispose();
          await tester.pumpWidget(const SizedBox.shrink());
          await closeTestStore(tester, store);
        }
      },
    );
  }
}
