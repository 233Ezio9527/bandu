import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:bandu_reader/ai/chat_client.dart';
import 'package:bandu_reader/ai/fallback_request.dart';
import 'package:bandu_reader/ai/key_vault.dart';
import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/ai/pricing.dart';
import 'package:bandu_reader/ai/reported_token_usage.dart';
import 'package:bandu_reader/ai/task_routes.dart';
import 'package:bandu_reader/ai/usage_tracked_request.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

class _Transport extends ChatRequest {
  _Transport({
    this.attempts = 1,
    this.failure,
    this.text = '',
    this.counts = const ReportedTokenUsage(),
  });
  final ReportedTokenUsage counts;
  final int attempts;
  final ChatFailure? failure;
  final String text;
  final profiles = <ApiProfile>[];
  final keys = <String>[];
  @override
  Stream<ChatEvent> stream(
    ApiProfile profile,
    String key,
    List<Map<String, String>> messages, {
    Uri? testEndpoint,
  }) async* {
    profiles.add(profile);
    keys.add(key);
    final actualAttempts = math.min(attempts, profile.retries + 1);
    for (var attempt = 1; attempt <= actualAttempts; attempt++) {
      yield ChatEvent(attempt: attempt);
      if (beforeDispatch != null) await beforeDispatch!();
      if (cancelled) return;
    }
    if (text.isNotEmpty) yield ChatEvent(text: text, attempt: actualAttempts);
    if (failure != null) throw failure!;
    yield ChatEvent(
      finish: 'stop',
      attempt: actualAttempts,
      tokenUsage: counts,
      usage: counts.input != null && counts.output != null
          ? counts.input! + counts.output!
          : null,
    );
  }
}

class _Vault implements KeyVault {
  final reads = <String>[];
  Future<String?> Function(String)? lookup;
  @override
  Future<String?> read(String id) async {
    reads.add(id);
    return lookup == null ? 'backup-synthetic' : await lookup!(id);
  }

  @override
  Future<void> write(String id, String value) async {}
  @override
  Future<void> delete(String id) async {}
}

void main() {
  const p = ApiProfile(
        id: 'p',
        name: '主接口',
        baseUrl: 'https://primary.invalid',
        model: 'primary',
        retries: 2,
      ),
      b = ApiProfile(
        id: 'b',
        name: '备用接口',
        baseUrl: 'https://backup.invalid',
        model: 'backup',
        retries: 1,
      ),
      settings = CompanionSettings(profileId: 'p', fallbackProfileId: 'b'),
      transient = ChatFailure('temporary', retryable: true);
  late ReaderStore store;
  late AiRepository repository;
  late _Vault vault;
  late int book;
  setUp(() async {
    store = ReaderStore.forTest(NativeDatabase.memory());
    repository = AiRepository(store);
    vault = _Vault();
    book = await store.addBook('原创样本', '/mock.txt');
    await repository.saveProfile(p);
    await repository.saveProfile(b);
    await repository.saveSettings(book, settings);
  });
  tearDown(() => store.close());
  test('legacy defaults preserve the existing request instance and switching is opt-in', () {
    final decoded = CompanionSettings.decode(
      jsonEncode(settings.toJson()..remove('fallbackProfileId')),
    );
    expect(decoded.fallbackProfileId, isNull);
    final primary = _Transport();
    expect(
      withBookFallback(
        primary,
        createRequest: () => throw StateError('unused'),
        repository: repository,
        vault: vault,
        bookId: book,
        settings: decoded,
      ),
      same(primary),
    );
    expect(settings.copyWith(clearFallback: true).fallbackProfileId, isNull);
    expect(
      CompanionSettings.decode(jsonEncode(settings.toJson())).fallbackProfileId,
      'b',
    );
  });
  test('exhausted attempts share a three-dispatch budget and switch once with the correct model and key', () async {
    final primary = _Transport(attempts: 3, failure: transient),
        backup = _Transport(attempts: 2, text: '备用回答');
    var created = 0;
    final request = FallbackChatRequest(
      primary,
      createRequest: () {
        created++;
        return backup;
      },
      repository: repository,
      vault: vault,
      bookId: book,
      configuredProfileId: 'b',
    );
    final events = await request
        .stream(p, 'primary-synthetic', const [])
        .toList();
    expect(created, 1);
    expect(vault.reads, ['b']);
    expect(events.map((e) => e.attempt).toSet(), {1, 2, 3});
    expect(primary.profiles.single.retries, 1);
    expect(backup.profiles.single.retries, 0);
    expect(
      (await repository.profiles()).firstWhere((e) => e.id == 'p').retries,
      2,
    );
    expect(
      (await repository.profiles()).firstWhere((e) => e.id == 'b').retries,
      1,
    );
    expect(events.first.profile!.retries, 2);
    expect(events.last.profile!.retries, 1);
    expect(
      events
          .where((e) => e.profile?.id == 'b')
          .every((e) => e.profile!.model == 'backup'),
      true,
    );
    expect(events.where((e) => e.notice.isNotEmpty).length, 1);
    expect(events.map((e) => e.text).join(), '备用回答');
    expect(primary.keys, ['primary-synthetic']);
    expect(backup.keys, ['backup-synthetic']);
  });
  test(
    'each attempt retains actual API, model, output cap and immutable price',
    () async {
      const firstPrice = ApiPricing(
            model: 'primary',
            currency: 'CNY',
            inputMicroPerMillion: 2000000,
            outputMicroPerMillion: 3000000,
          ),
          backupPrice = ApiPricing(
            model: 'backup',
            currency: 'USD',
            inputMicroPerMillion: 1000000,
            outputMicroPerMillion: 2000000,
          );
      final charged = ApiProfile.fromJson({
            ...p.toJson(),
            'maxTokens': 128,
            'pricing': firstPrice.toJson(),
          }),
          savedBackup = ApiProfile.fromJson({
            ...b.toJson(),
            'maxTokens': 1024,
            'pricing': backupPrice.toJson(),
          });
      await repository.saveProfile(charged);
      await repository.saveProfile(savedBackup);
      final backup = _Transport(
        attempts: 2,
        text: '备用😀',
        counts: const ReportedTokenUsage(input: 10, output: 2),
      );
      final request = UsageTrackedRequest(
        withBookFallback(
          _Transport(attempts: 3, failure: transient),
          createRequest: () => backup,
          repository: repository,
          vault: vault,
          bookId: book,
          settings: settings,
        ),
        store: store,
        bookId: book,
        task: AiTask.explanation,
      );
      final events = await request.stream(charged, 'primary-synthetic', const [
        {'role': 'user', 'content': '合成样本'},
      ]).toList();
      expect(events.last.profile!.id, 'b');
      expect(events.last.usage, 12);
      final rows = await store
          .customSelect('SELECT * FROM ai_usage_attempts ORDER BY id')
          .get();
      expect(rows.length, 3);
      expect(rows.map((r) => r.read<String>('profile_id')).toList(), [
        'p',
        'p',
        'b',
      ]);
      expect(rows.map((r) => r.read<String>('model')).toList(), [
        'primary',
        'primary',
        'backup',
      ]);
      expect(rows.every((r) => r.read<int>('output_limit') == 128), true);
      expect(
        rows.take(2).every((r) => r.read<String>('state') == 'retried'),
        true,
      );
      expect(rows.last.read<String>('state'), 'complete');
      expect(rows.last.read<int>('reported_input'), 10);
      expect(rows.last.read<int>('reported_output'), 2);
      expect(
        jsonDecode(rows.first.read<String>('pricing_json'))['currency'],
        'CNY',
      );
      expect(
        jsonDecode(rows.last.read<String>('pricing_json'))['currency'],
        'USD',
      );
      final saved = rows.last.read<String>('pricing_json');
      await repository.saveProfile(
        ApiProfile.fromJson({...savedBackup.toJson(), 'pricing': null}),
      );
      expect(
        (await store
                .customSelect(
                  'SELECT pricing_json FROM ai_usage_attempts ORDER BY id DESC LIMIT 1',
                )
                .getSingle())
            .read<String>('pricing_json'),
        saved,
      );
    },
  );
  for (final partial in [false, true]) {
    test(
      'authentication errors and partial streamed answers do not switch: partial=$partial',
      () async {
        var created = 0;
        final texts = <String>[];
        final request = FallbackChatRequest(
          _Transport(
            text: partial ? '保留这一半' : '',
            failure: partial ? transient : const ChatFailure('auth'),
          ),
          createRequest: () {
            created++;
            return _Transport();
          },
          repository: repository,
          vault: vault,
          bookId: book,
          configuredProfileId: 'b',
        );
        await expectLater(
          request.stream(p, 'primary-synthetic', const []).map((e) {
            texts.add(e.text);
            return e;
          }).drain<void>(),
          throwsA(isA<ChatFailure>()),
        );
        expect(created, 0);
        expect(vault.reads, isEmpty);
        expect(texts.join(), partial ? '保留这一半' : '');
      },
    );
  }
  for (final cancel in [true, false]) {
    test(
      'pending backup key cannot outlive cancellation or disabling: cancel=$cancel',
      () async {
        final key = Completer<String?>();
        vault.lookup = (_) => key.future;
        var created = 0;
        final request = FallbackChatRequest(
          _Transport(failure: transient),
          createRequest: () {
            created++;
            return _Transport();
          },
          repository: repository,
          vault: vault,
          bookId: book,
          configuredProfileId: 'b',
        );
        final pending = request
            .stream(p, 'primary-synthetic', const [])
            .toList();
        final checked = cancel ? null : expectLater(pending, throwsStateError);
        for (var i = 0; i < 100 && vault.reads.isEmpty; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 1));
        }
        expect(vault.reads, ['b']);
        if (cancel) {
          request.cancel();
        } else {
          await repository.saveSettings(
            book,
            settings.copyWith(clearFallback: true),
          );
        }
        key.complete('backup-synthetic');
        if (cancel) {
          expect((await pending).every((e) => e.profile?.id == 'p'), true);
        } else {
          await checked;
        }
        expect(created, 0);
      },
    );
  }
  test(
    'a task already using the backup configuration cannot switch to itself',
    () async {
      var created = 0;
      final request = FallbackChatRequest(
        _Transport(failure: transient),
        createRequest: () {
          created++;
          return _Transport();
        },
        repository: repository,
        vault: vault,
        bookId: book,
        configuredProfileId: 'p',
      );
      await expectLater(
        request.stream(p, 'primary-synthetic', const []).drain<void>(),
        throwsA(isA<ChatFailure>()),
      );
      expect(created, 0);
      expect(vault.reads, isEmpty);
    },
  );
}
