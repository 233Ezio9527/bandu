import 'package:bandu_reader/data/schema_version.dart';

import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/ai/chat_client.dart';
import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/ai/task_routes.dart';
import 'package:bandu_reader/ai/usage_tracked_request.dart';
import 'package:bandu_reader/data/library_backup.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

class _Events extends ChatRequest {
  _Events(this.events);
  final Stream<ChatEvent> Function() events;
  @override
  Stream<ChatEvent> stream(
    ApiProfile profile,
    String key,
    List<Map<String, String>> messages, {
    Uri? testEndpoint,
  }) => events();
}

void main() {
  const profile = ApiProfile(
    id: 'api',
    name: '测试接口',
    baseUrl: 'https://example.invalid/v1',
    model: 'model',
    maxTokens: 128,
  );
  const messages = [
    {'role': 'user', 'content': '私有输入'},
  ];
  late ReaderStore store;
  late int book, other;
  setUp(() async {
    store = ReaderStore.forTest(NativeDatabase.memory());
    book = await store.addBook('用量', '/owned.txt');
    other = await store.addBook('隔离', '/other.txt');
  });
  tearDown(() => store.close());
  UsageTrackedRequest tracked(Stream<ChatEvent> Function() events) =>
      UsageTrackedRequest(
        _Events(events),
        store: store,
        bookId: book,
        task: AiTask.explanation,
      );

  test(
    'reported totals from separate attempts add while duplicate chunks do not',
    () async {
      final request = tracked(() async* {
        yield const ChatEvent(usage: 7, attempt: 1);
        yield const ChatEvent(attempt: 2);
        yield const ChatEvent(text: '回答', usage: 13, attempt: 2);
        yield const ChatEvent(usage: 13, finish: 'stop', attempt: 2);
      });
      final events = await request.stream(profile, 'local', messages).toList();
      expect(events.last.usage, 20);
      expect((await store.usageTotals()).reportedTokens, 20);
      expect((await store.usageTotals()).unknownAttempts, 0);
    },
  );
  test(
    'API connection probes have no book and stay outside per-book totals',
    () async {
      final request = UsageTrackedRequest(
        _Events(() async* {
          yield const ChatEvent(text: '连接成功', usage: 3, finish: 'stop');
        }),
        store: store,
        bookId: null,
        task: AiTask.apiProbe,
      );
      await request.stream(profile, 'local', messages).toList();
      expect((await store.usageTotals()).reportedTokens, 3);
      expect((await store.usageTotals(bookId: book)).calls, 0);
      final row = (await store.usageAttempts()).single;
      expect(row.bookId, isNull);
      expect(row.bookTitle, '接口连接测试');
    },
  );
  test('cumulative usage is counted once and ledger contains no content or credentials', () async {
    final request = tracked(() async* {
      yield const ChatEvent(text: '回答');
      yield const ChatEvent(usage: 13);
      yield const ChatEvent(usage: 13);
      yield const ChatEvent(usage: 10, finish: 'stop');
    });
    final events = await request
        .stream(profile, 'do-not-store-key', messages)
        .toList();
    expect(events.last.usage, 13);
    final row = (await store.usageAttempts(bookId: book)).single;
    expect(row.state, 'complete');
    expect(row.reportedTotal, 13);
    expect(row.inputBytes, utf8.encode('私有输入').length);
    expect(row.outputBytes, 6);
    final totals = await store.usageTotals(bookId: book);
    expect(totals.calls, 1);
    expect(totals.attempts, 1);
    expect(totals.reportedTokens, 13);
    expect(totals.unknownAttempts, 0);
    expect(totals.estimatedTextMax, 0);
    final raw =
        (await store
                .customSelect('SELECT * FROM ai_usage_attempts')
                .getSingle())
            .data
            .values
            .join('|');
    expect(raw, isNot(contains('do-not-store-key')));
    expect(raw, isNot(contains('私有输入')));
    expect(raw, isNot(contains('回答')));
    expect(request.cancelled, false);
  });
  test('retry attempts group under one call while unknown failed attempt remains visible', () async {
    final request = tracked(() async* {
      yield const ChatEvent(attempt: 1);
      yield const ChatEvent(attempt: 2);
      yield const ChatEvent(text: '重试后回答', attempt: 2);
      yield const ChatEvent(usage: 21, finish: 'stop', attempt: 2);
    });
    await request.stream(profile, 'local', messages).toList();
    final rows = await store.usageAttempts(bookId: book);
    expect(rows.map((r) => r.state), ['complete', 'retried']);
    expect(rows[0].callId, rows[1].callId);
    expect(rows[1].reportedTotal, isNull);
    final totals = await store.usageTotals(bookId: book);
    expect(totals.calls, 1);
    expect(totals.attempts, 2);
    expect(totals.reportedTokens, 21);
    expect(totals.unknownAttempts, 1);
    expect(totals.estimatedTextMax, greaterThan(0));
    expect((await store.usageTotals(bookId: other)).calls, 0);
  });
  test(
    'partial failure and invalid usage retain bytes with unknown statistics',
    () async {
      final request = tracked(() async* {
        yield const ChatEvent(text: '部分', usage: -5);
        throw const ChatFailure('中断');
      });
      await expectLater(
        request.stream(profile, 'local', messages).toList(),
        throwsA(isA<ChatFailure>()),
      );
      final row = (await store.usageAttempts()).single;
      expect(row.state, 'failed');
      expect(row.outputBytes, 6);
      expect(row.reportedTotal, isNull);
      final totals = await store.usageTotals();
      expect(totals.unknownAttempts, 1);
      expect(totals.reportedTokens, 0);
      expect(totals.estimatedTextMax, greaterThan(totals.estimatedTextMin));
    },
  );
  test('cancel before dispatch makes no record; cancelled subscription is retained', () async {
    var entered = false;
    final before = tracked(() async* {
      entered = true;
      yield const ChatEvent(text: '不发送');
    });
    before.cancel();
    await before.stream(profile, 'local', messages).toList();
    expect(entered, false);
    expect(await store.usageAttempts(), isEmpty);
    final during = tracked(() async* {
      yield const ChatEvent(text: '部分');
      yield const ChatEvent(text: '后续');
    });
    await during.stream(profile, 'local', messages).take(1).toList();
    // Stream cancellation runs the generator's async finally before DB close.
    for (
      var i = 0;
      i < 50 && (await store.usageAttempts()).single.state == 'running';
      i++
    ) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    final row = (await store.usageAttempts()).single;
    expect(row.state, 'cancelled');
    expect(row.reportedTotal, isNull);
    expect(row.outputBytes, 6);
  });
  test('pagination, monotonic counts and interrupted recovery preserve existing reports', () async {
    for (var i = 0; i < 65; i++) {
      final id = await store.beginUsageAttempt(
        bookId: book,
        callId: 'call-$i',
        attempt: 1,
        task: 'explanation',
        profileId: 'api',
        profileName: '测试',
        model: 'model',
        inputBytes: 12,
        messageCount: 1,
        outputLimit: 128,
      );
      if (i == 0) {
        await store.updateUsageAttempt(id, outputBytes: 12, reportedTotal: 20);
        await store.updateUsageAttempt(id, outputBytes: 3, reportedTotal: 2);
      }
    }
    final first = await store.usageAttempts(bookId: book);
    final second = await store.usageAttempts(
      bookId: book,
      before: first.last.id,
    );
    final third = await store.usageAttempts(
      bookId: book,
      before: second.last.id,
    );
    expect([first.length, second.length, third.length], [30, 30, 5]);
    expect(
      {
        ...first.map((r) => r.id),
        ...second.map((r) => r.id),
        ...third.map((r) => r.id),
      }.length,
      65,
    );
    await store.recoverUsageAttempts();
    final rows = await store.usageAttempts(
      bookId: book,
      before: second.last.id,
    );
    expect(rows.last.reportedTotal, 20);
    expect(rows.last.outputBytes, 12);
    expect(rows.every((r) => r.state == 'interrupted'), true);
    expect((await store.usageTotals()).pendingAttempts, 0);
    expect((await store.usageTotals()).unknownAttempts, 64);
  });
  test('current full backup preserves usage and task settings', () async {
    final root = await Directory.systemTemp.createTemp('bandu-usage-backup-');
    final file = File('${root.path}/originals/one.txt');
    await file.parent.create(recursive: true);
    await file.writeAsString('正文');
    final disk = ReaderStore(File('${root.path}/reader.sqlite'));
    try {
      final id = await disk.addBook('备份用量', file.path);
      await disk.addBlocks(id, [const TextBlock(0, 0, '正文')]);
      await disk.setState(id, 'ready');
      await AiRepository(disk).saveSettings(
        id,
        const CompanionSettings(
          profileId: 'api',
          taskRoutes: {AiTask.ideaSummary: AiTaskRoute(model: 'summary')},
        ),
      );
      final record = await disk.beginUsageAttempt(
        bookId: id,
        callId: 'backup-call',
        attempt: 1,
        task: 'ideaSummary',
        profileId: 'api',
        profileName: '测试',
        model: 'summary',
        inputBytes: 9,
        messageCount: 1,
        outputLimit: 128,
      );
      await disk.updateUsageAttempt(
        record,
        outputBytes: 6,
        reportedTotal: 17,
        state: 'complete',
      );
      final backup = LibraryBackup(disk, root, root);
      final archive = await backup.create(Directory('${root.path}/work'));
      final preview = await backup.inspect(archive);
      expect(preview.metadata['schema'], readerSchemaVersion);
      final restored = ReaderStore(File('${preview.directory}/reader.sqlite'));
      try {
        final row = (await restored.usageAttempts()).single;
        expect(row.reportedTotal, 17);
        expect(row.model, 'summary');
        expect(row.state, 'complete');
        expect((await restored.usageTotals()).unknownAttempts, 0);
        expect(
          (await AiRepository(restored).settings(id))
              .taskRoutes[AiTask.ideaSummary],
          const AiTaskRoute(model: 'summary'),
        );
      } finally {
        await restored.close();
      }
    } finally {
      await disk.close();
      await root.delete(recursive: true);
    }
  });
}
