import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/ai/chat_client.dart';
import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/quota_policy.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/ai/task_routes.dart';
import 'package:bandu_reader/ai/templates.dart';
import 'package:bandu_reader/ai/usage_quota.dart';
import 'package:bandu_reader/ai/usage_tracked_request.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/core/source_fingerprint.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

class _Transport extends ChatRequest {
  _Transport({this.retry = false});
  final bool retry;
  final sent = <int>[];
  @override
  Stream<ChatEvent> stream(
    ApiProfile profile,
    String key,
    List<Map<String, String>> messages, {
    Uri? testEndpoint,
  }) async* {
    yield const ChatEvent();
    sent.add(1);
    if (retry) {
      yield const ChatEvent(attempt: 2);
      sent.add(2);
    }
    yield ChatEvent(
      text: '回答',
      usage: 10,
      attempt: retry ? 2 : 1,
      finish: '[DONE]',
    );
  }
}

class _RevokeOnAttempt extends ChatRequest {
  _RevokeOnAttempt(this.revoke);
  final void Function() revoke;
  final _inner = ChatRequest();
  @override
  Stream<ChatEvent> stream(
    ApiProfile profile,
    String key,
    List<Map<String, String>> messages, {
    Uri? testEndpoint,
  }) async* {
    _inner.beforeDispatch = () async {
      if (beforeDispatch != null) await beforeDispatch!();
    };
    await for (final event in _inner.stream(
      profile,
      key,
      messages,
      testEndpoint: testEndpoint,
    )) {
      revoke(); // The transport yielded its attempt, but has not opened a socket.
      yield event;
    }
  }

  @override
  void cancel() {
    super.cancel();
    _inner.cancel();
  }
}

void main() {
  late ReaderStore store;
  late AiRepository ai;
  late int book, other;
  var sequence = 0;
  const profile = ApiProfile(
    id: 'main',
    name: '测试',
    baseUrl: 'https://example.invalid/v1',
    model: 'synthetic',
  );
  const messages = [
    {'role': 'user', 'content': 'x'},
  ];
  setUp(() async {
    store = ReaderStore.forTest(NativeDatabase.memory());
    ai = AiRepository(store);
    book = await store.addBook('本书', '/synthetic.txt');
    other = await store.addBook('另书', '/other.txt');
    await ai.saveProfile(profile);
  });
  tearDown(() => store.close());

  Future<int> record({
    int? owner,
    String task = 'explanation',
    String api = 'main',
    int? usage = 5,
  }) async {
    final row = await store.beginUsageAttempt(
      bookId: owner,
      callId: 'seed-${++sequence}',
      attempt: 1,
      task: task,
      profileId: api,
      profileName: api,
      model: 'synthetic',
      inputBytes: 1,
      messageCount: 1,
      outputLimit: 64,
    );
    await store.updateUsageAttempt(
      row,
      outputBytes: 0,
      reportedTotal: usage,
      state: 'complete',
    );
    return row;
  }

  Future<void> policy(AiQuotaMode mode, int limit, {int after = 0}) =>
      ai.saveSettings(
        book,
        CompanionSettings(
          profileId: 'main',
          quota: AiQuotaPolicy(mode: mode, limit: limit, afterAttemptId: after),
        ),
      );
  UsageTrackedRequest tracked(
    _Transport transport, {
    void Function(String)? notice,
  }) => UsageTrackedRequest(
    transport,
    store: store,
    bookId: book,
    task: AiTask.explanation,
    onNotice: notice,
  );

  test('updated sources share a logical quota without copying or rewriting old ledger rows', () async {
    await store.setState(book, 'ready');
    await store.saveOriginalFingerprint(
      book,
      '本书.txt',
      'txt',
      SourceFingerprint('a' * 64, 1),
    );
    await record(owner: book, usage: 8);
    await record(owner: other, usage: 1000);
    await policy(AiQuotaMode.pause, 10);
    final next = await store.addBook('新版', '/updated.txt');
    await store.setState(next, 'ready');
    await store.saveOriginalFingerprint(
      next,
      '本书.txt',
      'txt',
      SourceFingerprint('b' * 64, 2),
    );
    await store.publishSourceVersion(
      await store.sourceUpdateTarget(book),
      next,
    );
    expect((await store.usageTotals(bookId: next)).attempts, 0);
    expect((await checkBookQuota(store, next)).countedTokens, 8);
    expect((await checkBookQuota(store, next)).reached, false);
    await record(owner: next, usage: 3);
    expect((await checkBookQuota(store, next)).countedTokens, 11);
    expect((await checkBookQuota(store, book)).countedTokens, 11);
    await expectLater(
      authorizeBookQuota(store, next),
      throwsA(isA<ChatFailure>()),
    );
    expect((await store.usageTotals(bookId: book)).reportedTokens, 8);
    expect((await store.usageTotals(bookId: other)).reportedTokens, 1000);
  });

  test('family quota reset uses its newest attempt and retains unknown and pending old-source usage', () async {
    await store.setState(book, 'ready');
    await store.saveOriginalFingerprint(
      book,
      '本书.txt',
      'txt',
      SourceFingerprint('a' * 64, 1),
    );
    await policy(AiQuotaMode.pause, 10000);
    final next = await store.addBook('新版', '/updated.txt');
    await store.setState(next, 'ready');
    await store.saveOriginalFingerprint(
      next,
      '本书.txt',
      'txt',
      SourceFingerprint('b' * 64, 2),
    );
    await store.publishSourceVersion(
      await store.sourceUpdateTarget(book),
      next,
    );
    await record(owner: next, usage: 2);
    final last = await record(owner: book, usage: null);
    expect(
      await store.latestUsageId(bookId: next, includeBookVersions: true),
      last,
    );
    expect(await store.latestUsageId(bookId: next), lessThan(last));
    expect((await checkBookQuota(store, next)).totals.unknownAttempts, 1);
    final pending = await store.beginUsageAttempt(
      bookId: book,
      callId: 'family-pending',
      attempt: 1,
      task: 'explanation',
      profileId: 'main',
      profileName: 'main',
      model: 'synthetic',
      inputBytes: 1,
      messageCount: 1,
      outputLimit: 64,
    );
    expect(
      (await store.usageTotals(
        bookId: next,
        filter: const AiUsageFilter(includeBookVersions: true),
      )).pendingAttempts,
      1,
    );
    await store.updateUsageAttempt(
      pending,
      outputBytes: 0,
      reportedTotal: 3,
      state: 'complete',
    );
    final settings = await ai.settings(next);
    await ai.saveSettings(
      next,
      settings.copyWith(
        quota: AiQuotaPolicy(
          mode: AiQuotaMode.pause,
          limit: 10,
          afterAttemptId: await store.latestUsageId(
            bookId: next,
            includeBookVersions: true,
          ),
        ),
      ),
    );
    expect((await checkBookQuota(store, next)).countedTokens, 0);
    await record(owner: book, usage: 4);
    expect((await checkBookQuota(store, next)).countedTokens, 4);
    expect((await checkBookQuota(store, book)).countedTokens, 4);
    expect((await checkBookQuota(store, book)).policy.limit, 10);
  });

  test('legacy settings default unlimited; round baseline and policy survive JSON and template copy', () async {
    final old = const CompanionSettings().toJson()..remove('quota');
    expect(CompanionSettings.decode(jsonEncode(old)).quota.enabled, false);
    await policy(AiQuotaMode.pause, 1234, after: 27);
    final saved = await ai.settings(book);
    final copy = applyCompanionPreferences(
      saved,
      const CompanionSettings(tone: '客观讲解'),
    );
    expect(copy.quota.mode, AiQuotaMode.pause);
    expect(copy.quota.afterAttemptId, 27);
    expect(
      CompanionSettings.decode(jsonEncode(copy.toJson())).quota.limit,
      1234,
    );
    expect(saved.copyWith(recall: false).quota.limit, 1234);
    expect(
      () => AiQuotaPolicy.decode({
        'mode': 'pause',
        'limit': 0,
        'afterAttemptId': 0,
      }),
      throwsFormatException,
    );
    expect(
      () => const AiQuotaPolicy(mode: AiQuotaMode.warn, limit: -1).validate(),
      throwsFormatException,
    );
  });
  test('default unlimited sends despite existing usage; no metadata for a pre-cancelled request', () async {
    await record(owner: book, usage: 999999);
    final transport = _Transport();
    await tracked(transport)
        .stream(profile, 'synthetic-key', messages)
        .drain<void>();
    expect(transport.sent, [1]);
    expect((await store.usageTotals(bookId: book)).reportedTokens, 1000009);
    final cancelled = tracked(_Transport())..cancel();
    await cancelled.stream(profile, 'synthetic-key', messages).drain<void>();
    expect((await store.usageTotals(bookId: book)).attempts, 2);
  });
  test('pause prevents transport and new ledger rows, independent of foreign/global usage', () async {
    await record(owner: other, usage: 1000);
    await record(task: 'apiProbe', usage: 1000);
    await policy(AiQuotaMode.pause, 5);
    final allowed = _Transport();
    await tracked(allowed).stream(profile, 'key', messages).drain<void>();
    expect(allowed.sent, [1]);
    final blocked = _Transport();
    await expectLater(
      tracked(blocked).stream(profile, 'key', messages).drain<void>(),
      throwsA(isA<ChatFailure>()),
    );
    expect(blocked.sent, isEmpty);
    expect((await store.usageTotals(bookId: book)).attempts, 1);
    expect((await store.usageTotals()).reportedTokens, 2010);
  });
  test('warning continues, reports crossing after completion, preserves response and known/unknown distinction', () async {
    await policy(AiQuotaMode.warn, 5);
    final notices = <String>[];
    final events = await tracked(
      _Transport(),
      notice: notices.add,
    ).stream(profile, 'key', messages).toList();
    expect(events.last.text, '回答');
    expect(notices.single, contains('仅提醒'));
    await record(owner: book, usage: null);
    final check = await checkBookQuota(store, book);
    expect(check.countedTokens, 59);
    expect(check.totals.reportedTokens, 10);
    expect(check.totals.unknownAttempts, 1);
  });
  test(
    'quota is checked before a transport retry opens its second socket',
    () async {
      await policy(AiQuotaMode.pause, 1);
      final transport = _Transport(retry: true);
      await expectLater(
        tracked(transport).stream(profile, 'key', messages).drain<void>(),
        throwsA(isA<ChatFailure>()),
      );
      expect(transport.sent, [1]);
      final rows = await store.usageAttempts(bookId: book);
      expect(rows.length, 1);
      expect(rows.single.state, 'retried');
      expect(rows.single.reportedTotal, isNull);
      expect((await checkBookQuota(store, book)).countedTokens, 49);
    },
  );
  test(
    'real HTTP retry is blocked before a second request reaches the server',
    () async {
      await policy(AiQuotaMode.pause, 1);
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      var received = 0;
      final subscription = server.listen((request) async {
        received++;
        await request.drain<void>();
        request.response.statusCode = 503;
        request.response.write('temporary');
        await request.response.close();
      });
      try {
        final request = UsageTrackedRequest(
          ChatRequest(),
          store: store,
          bookId: book,
          task: AiTask.explanation,
        );
        await expectLater(
          request
              .stream(
                profile,
                'local-test',
                messages,
                testEndpoint: Uri.parse(
                  'http://127.0.0.1:${server.port}/v1/chat/completions',
                ),
              )
              .drain<void>(),
          throwsA(isA<ChatFailure>()),
        );
        expect(received, 1);
        final rows = await store.usageAttempts(bookId: book);
        expect(rows.length, 1);
        expect(rows.single.state, 'retried');
      } finally {
        await subscription.cancel();
        await server.close(force: true);
      }
    },
  );

  test(
    'rejected permission before metadata creates no attempt or transport',
    () async {
      final synthetic = _Transport();
      final wrapper = tracked(synthetic)
        ..beforeDispatch = () async {
          throw StateError('排队期间许可变化');
        };
      await expectLater(
        wrapper.stream(profile, 'key', messages).drain<void>(),
        throwsStateError,
      );
      expect(synthetic.sent, isEmpty);
      expect((await store.usageTotals(bookId: book)).attempts, 0);
    },
  );

  test('metadata completion and raw attempt yield both recheck permission before transport', () async {
    final synthetic = _Transport();
    final wrapper = tracked(synthetic)
      ..beforeDispatch = () async {
        final pending = (await store.usageTotals(bookId: book)).pendingAttempts;
        if (pending == 0) return;
        expect(pending, 1);
        throw StateError('许可变化');
      };
    await expectLater(
      wrapper.stream(profile, 'key', messages).drain<void>(),
      throwsStateError,
    );
    expect(synthetic.sent, isEmpty);
    expect((await store.usageAttempts(bookId: book)).single.state, 'failed');
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    var received = 0, revoked = false;
    final subscription = server.listen((request) async {
      received++;
      request.response.statusCode = 500;
      await request.response.close();
    });
    try {
      final guarded =
          UsageTrackedRequest(
              _RevokeOnAttempt(() => revoked = true),
              store: store,
              bookId: book,
              task: AiTask.explanation,
            )
            ..beforeDispatch = () async {
              if (revoked) throw StateError('发送前范围变化');
            };
      await expectLater(
        guarded
            .stream(
              profile,
              'local',
              messages,
              testEndpoint: Uri.parse('http://127.0.0.1:${server.port}/'),
            )
            .drain<void>(),
        throwsStateError,
      );
      expect(revoked, true);
      expect(received, 0);
      expect((await store.usageTotals(bookId: book)).attempts, 2);
    } finally {
      await subscription.cancel();
      await server.close(force: true);
    }
  });

  test('a new round excludes earlier attempts but retains full history and per-book isolation', () async {
    final latest = await record(owner: book, usage: 100);
    await policy(AiQuotaMode.pause, 5, after: latest);
    expect(await store.latestUsageId(bookId: book), latest);
    expect((await checkBookQuota(store, book)).countedTokens, 0);
    await tracked(_Transport()).stream(profile, 'key', messages).drain<void>();
    expect((await checkBookQuota(store, book)).countedTokens, 10);
    expect((await store.usageTotals(bookId: book)).reportedTokens, 110);
    expect((await store.usageAttempts(bookId: book)).length, 2);
  });
  test('combined API/task/date filters keep exact microsecond and local-day boundaries, totals match rows', () async {
    final stamps = [
      '2026-10-16T15:59:59.999999Z',
      '2026-10-16T16:00:00.000Z',
      '2026-10-16T16:00:00.000001Z',
      '2026-10-17T15:59:59.999999Z',
      '2026-10-17T16:00:00.000Z',
    ];
    for (final stamp in stamps) {
      final id = await record(owner: book, api: 'gone', task: 'ideaSummary');
      await store.customStatement(
        'UPDATE ai_usage_attempts SET started=? WHERE id=?',
        [stamp, id],
      );
    }
    await record(owner: book, task: 'explanation');
    await record(owner: other, api: 'gone', task: 'ideaSummary');
    final filter = AiUsageFilter(
      profileId: 'gone',
      task: 'ideaSummary',
      from: DateTime.parse('2026-10-17T00:00:00+08:00'),
      until: DateTime.parse('2026-10-18T00:00:00+08:00'),
    );
    final rows = await store.usageAttempts(bookId: book, filter: filter);
    expect(rows.map((r) => r.started), stamps.sublist(1, 4).reversed);
    final totals = await store.usageTotals(bookId: book, filter: filter);
    expect(totals.calls, 3);
    expect(totals.reportedTokens, 15);
    expect(
      (await store.usageProfiles()).map((r) => r.id),
      containsAll(['main', 'gone']),
    );
    expect(
      () => const AiUsageFilter(profileId: "x' OR 1=1").validate(),
      throwsArgumentError,
    );
  });
}
