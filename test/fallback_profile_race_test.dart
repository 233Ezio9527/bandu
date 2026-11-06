import 'dart:async';

import 'package:bandu_reader/ai/chat_client.dart';
import 'package:bandu_reader/ai/fallback_request.dart';
import 'package:bandu_reader/ai/key_vault.dart';
import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/pricing.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/ai/reported_token_usage.dart';
import 'package:bandu_reader/ai/task_routes.dart';
import 'package:bandu_reader/ai/usage_tracked_request.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

const _primary = ApiProfile(
  id: 'primary',
  name: '主模拟',
  baseUrl: 'https://primary.invalid',
  model: 'primary-model',
  maxTokens: 128,
  retries: 0,
);
const _pricing = ApiPricing(
  model: 'backup-model',
  currency: 'CNY',
  inputMicroPerMillion: 100,
  outputMicroPerMillion: 200,
);
const _backup = ApiProfile(
  id: 'backup',
  name: '备用模拟',
  baseUrl: 'https://backup.invalid',
  model: 'backup-model',
  maxTokens: 2048,
  retries: 1,
  pricing: _pricing,
);
const _settings = CompanionSettings(
  profileId: 'primary',
  fallbackProfileId: 'backup',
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
    entered.complete();
    if (delayed) await release.future;
    return 'synthetic-cached-backup-key';
  }

  @override
  Future<void> write(String id, String value) async {}
  @override
  Future<void> delete(String id) async {}
}

// Dispatches are recorded after the exact guard the real transport calls before
// opening its socket. Entering stream() alone is not evidence of a dispatch.
class _Transport extends ChatRequest {
  _Transport({this.primary = false, this.attempts = 1, this.blockAttempt});
  final bool primary;
  final int attempts;
  final int? blockAttempt;
  final entered = Completer<void>(), release = Completer<void>();
  final dispatched = <ApiProfile>[];
  int attempt = 0;
  Future<void> gate() async {
    if (attempt == blockAttempt) {
      entered.complete();
      await release.future;
    }
  }

  @override
  Stream<ChatEvent> stream(
    ApiProfile profile,
    String key,
    List<Map<String, String>> messages, {
    Uri? testEndpoint,
  }) async* {
    for (attempt = 1; attempt <= attempts; attempt++) {
      yield ChatEvent(attempt: attempt);
      await beforeDispatch?.call();
      if (cancelled) return;
      dispatched.add(profile);
    }
    if (primary) {
      throw const ChatFailure('synthetic transient', retryable: true);
    }
    yield ChatEvent(
      text: '备用合成回答',
      finish: 'stop',
      attempt: attempts,
      usage: 12,
      tokenUsage: const ReportedTokenUsage(input: 8, output: 4),
    );
  }
}

void main() {
  for (final stage in ['key', 'dispatch', 'retry']) {
    for (final change in [
      'delete',
      'endpoint',
      'model',
      'fallbackRoute',
      'secret',
      'credentialRef',
    ]) {
      test(
        'backup $change during $stage await never sends stale configuration; usage keeps only honest attempt states',
        () async {
          final store = ReaderStore.forTest(NativeDatabase.memory());
          final ai = AiRepository(store),
              vault = _Vault(delayed: stage == 'key');
          final primary = _Transport(primary: true);
          final backup = _Transport(
            attempts: stage == 'retry' ? 2 : 1,
            blockAttempt: stage == 'key'
                ? null
                : stage == 'retry'
                ? 2
                : 1,
          );
          backup.beforeDispatch = backup.gate;
          var created = 0;
          try {
            final book = await store.addBook('纯模拟备用竞态', '/synthetic.txt');
            await ai.saveProfile(_primary);
            await ai.saveProfile(_backup);
            await ai.saveSettings(book, _settings);
            final fallback = FallbackChatRequest(
              primary,
              createRequest: () {
                created++;
                return backup;
              },
              repository: ai,
              vault: vault,
              bookId: book,
              configuredProfileId: 'backup',
            );
            final request = UsageTrackedRequest(
              fallback,
              store: store,
              bookId: book,
              task: AiTask.explanation,
            );
            final checked = expectLater(
              request
                  .stream(_primary, 'synthetic-primary-key', const [])
                  .toList(),
              throwsStateError,
            );
            if (stage == 'key') {
              await vault.entered.future;
            } else {
              await backup.entered.future;
            }
            switch (change) {
              case 'secret':
                vault.revision++;
              case 'credentialRef':
                await ai.saveProfile(
                  ApiProfile.fromJson({
                    ..._backup.toJson(),
                    'credentialRef': 'synthetic_new_backup_slot',
                  }),
                );
                expect(vault.revision, 0);
              case 'delete':
                await ai.deleteProfile('backup');
              case 'endpoint':
                await ai.saveProfile(
                  ApiProfile.fromJson({
                    ..._backup.toJson(),
                    'baseUrl': 'https://edited.invalid',
                  }),
                );
              case 'model':
                await ai.saveProfile(
                  ApiProfile.fromJson({
                    ..._backup.toJson(),
                    'model': 'edited-model',
                  }),
                );
              case 'fallbackRoute':
                await ai.saveSettings(
                  book,
                  _settings.copyWith(clearFallback: true),
                );
            }
            if (stage == 'key') {
              vault.release.complete();
            } else {
              backup.release.complete();
            }
            await checked;
            expect(primary.dispatched, hasLength(1));
            expect(backup.dispatched, hasLength(stage == 'retry' ? 1 : 0));
            expect(created, stage == 'key' ? 0 : 1);
            final rows = await store
                .customSelect(
                  'SELECT profile_id,model,output_bytes,reported_total,state,output_limit FROM ai_usage_attempts ORDER BY id',
                )
                .get();
            expect(
              rows,
              hasLength(
                stage == 'key'
                    ? 1
                    : stage == 'retry'
                    ? 3
                    : 2,
              ),
            );
            expect(rows.first.read<String>('profile_id'), 'primary');
            expect(rows.last.read<String>('state'), 'failed');
            for (final row in rows.skip(1)) {
              expect(row.read<String>('profile_id'), 'backup');
              expect(row.read<String>('model'), 'backup-model');
              expect(row.read<int>('output_limit'), 128);
              expect(row.read<int>('output_bytes'), 0);
              expect(row.readNullable<int>('reported_total'), isNull);
            }
            if (stage == 'retry') {
              expect(rows[1].read<String>('state'), 'retried');
            }
            expect((await store.usageTotals()).reportedTokens, 0);
          } finally {
            if (!vault.release.isCompleted) vault.release.complete();
            if (!backup.release.isCompleted) backup.release.complete();
            await store.close();
          }
        },
      );
    }
  }
  test('pricing-only pool edit retains captured backup price and its clamped output limit', () async {
    final store = ReaderStore.forTest(NativeDatabase.memory());
    final ai = AiRepository(store), vault = _Vault(delayed: true);
    final backup = _Transport();
    try {
      final book = await store.addBook('价格快照', '/synthetic.txt');
      await ai.saveProfile(_primary);
      await ai.saveProfile(_backup);
      await ai.saveSettings(book, _settings);
      final request = UsageTrackedRequest(
        FallbackChatRequest(
          _Transport(primary: true),
          createRequest: () => backup,
          repository: ai,
          vault: vault,
          bookId: book,
          configuredProfileId: 'backup',
        ),
        store: store,
        bookId: book,
        task: AiTask.explanation,
      );
      final pending = request
          .stream(_primary, 'synthetic-primary-key', const [])
          .toList();
      await vault.entered.future;
      await ai.saveProfile(
        ApiProfile.fromJson({
          ..._backup.toJson(),
          'pricing': const ApiPricing(
            model: 'backup-model',
            currency: 'CNY',
            inputMicroPerMillion: 900,
            outputMicroPerMillion: 900,
          ).toJson(),
        }),
      );
      vault.release.complete();
      expect((await pending).map((e) => e.text).join(), '备用合成回答');
      expect(backup.dispatched.single.maxTokens, 128);
      expect(
        backup.dispatched.single.matchingPricing!.inputMicroPerMillion,
        100,
      );
      final saved = await store
          .customSelect(
            "SELECT pricing_json,reported_total,state FROM ai_usage_attempts WHERE profile_id='backup'",
          )
          .getSingle();
      expect(saved.read<String>('pricing_json'), contains('100'));
      expect(saved.read<String>('pricing_json'), isNot(contains('900')));
      expect(saved.readNullable<int>('reported_total'), 12);
      expect(saved.read<String>('state'), 'complete');
    } finally {
      if (!vault.release.isCompleted) vault.release.complete();
      await store.close();
    }
  });
}
