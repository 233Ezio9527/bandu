import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/ai/chat_client.dart';
import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/pricing.dart';
import 'package:bandu_reader/ai/reported_token_usage.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/ai/task_routes.dart';
import 'package:bandu_reader/ai/usage_tracked_request.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/library_backup.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart' as sql;

import 'helpers/legacy_schema.dart';

const pricing = ApiPricing(
  model: 'm',
  currency: 'CNY',
  inputMicroPerMillion: 2000000,
  outputMicroPerMillion: 3000000,
);
const profile = ApiProfile(
  id: 'p',
  name: '单价快照',
  model: 'm',
  baseUrl: 'https://example.invalid',
  pricing: pricing,
);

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
  test('local HTTP transport preserves usage-only SSE statistics through the ledger', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0),
        store = ReaderStore.forTest(NativeDatabase.memory());
    var calls = 0;
    server.listen((request) async {
      calls++;
      await request.drain<void>();
      request.response.headers.contentType = ContentType(
        'text',
        'event-stream',
        charset: 'utf-8',
      );
      request.response.write(
        'data: ${jsonEncode({
          'choices': [
            {
              'delta': {'content': '合成回答'},
              'finish_reason': null,
            },
          ],
        })}\n\n',
      );
      request.response.write(
        'data: ${jsonEncode({
          'choices': [
            {'delta': {}, 'finish_reason': 'stop'},
          ],
        })}\n\n',
      );
      request.response.write(
        'data: ${jsonEncode({
          'choices': [],
          'usage': {
            'prompt_tokens': 100,
            'completion_tokens': 20,
            'total_tokens': 120,
            'prompt_tokens_details': {'cached_tokens': 60},
          },
        })}\n\n',
      );
      request.response.write('data: [DONE]\n\n');
      await request.response.close();
    });
    try {
      final book = await store.addBook('本机传输', '/synthetic.txt');
      final tracked = UsageTrackedRequest(
        ChatRequest(),
        store: store,
        bookId: book,
        task: AiTask.explanation,
      );
      await tracked.stream(
        profile,
        'synthetic-key-only',
        [
          {'role': 'user', 'content': '测试'},
        ],
        testEndpoint: Uri.parse(
          'http://127.0.0.1:${server.port}/chat/completions',
        ),
      ).toList();
      final row = (await store.usageAttempts()).single;
      expect(row.reportedInput, 100);
      expect(row.reportedOutput, 20);
      expect(row.reportedCachedInput, 60);
      expect(row.reportedTotal, 120);
      expect(row.approximateCharge!.display, '0.000260 CNY');
      expect(row.state, 'complete');
      expect(calls, 1);
    } finally {
      await server.close(force: true);
      await store.close();
    }
  });
  test(
    'inconsistent provider totals stay visible but cannot imply a charge',
    () async {
      final store = ReaderStore.forTest(NativeDatabase.memory());
      try {
        final book = await store.addBook('不一致统计', '/synthetic.txt');
        final row = await store.beginUsageAttempt(
          bookId: book,
          callId: 'mismatch',
          attempt: 1,
          task: 'explanation',
          profileId: 'p',
          profileName: '测试',
          model: 'm',
          inputBytes: 6,
          messageCount: 1,
          outputLimit: 128,
          pricing: pricing,
        );
        await store.updateUsageAttempt(
          row,
          outputBytes: 3,
          reportedTotal: 11,
          reportedInput: 10,
          reportedOutput: 2,
          state: 'complete',
        );
        final saved = (await store.usageAttempts()).single;
        expect(saved.reportedTotal, 11);
        expect(saved.reportedInput, 10);
        expect(saved.reportedOutput, 2);
        expect(saved.reportedCountsConsistent, false);
        expect(saved.approximateCharge, isNull);
        expect((await store.usageCosts()).pricedAttempts, 0);
      } finally {
        await store.close();
      }
    },
  );
  test('retry split counts and prices remain per attempt while old totals keep their meaning', () async {
    final store = ReaderStore.forTest(NativeDatabase.memory());
    try {
      final book = await store.addBook('合成样本', '/synthetic.txt');
      final request = UsageTrackedRequest(
        _Events(() async* {
          yield const ChatEvent(
            usage: 120,
            tokenUsage: ReportedTokenUsage(
              input: 100,
              output: 20,
              cachedInput: 60,
            ),
          );
          yield const ChatEvent(
            usage: 120,
            tokenUsage: ReportedTokenUsage(
              input: 100,
              output: 20,
              cachedInput: 60,
            ),
          );
          yield const ChatEvent(attempt: 2);
          yield const ChatEvent(
            attempt: 2,
            usage: 240,
            tokenUsage: ReportedTokenUsage(input: 200, output: 40),
          );
        }),
        store: store,
        bookId: book,
        task: AiTask.explanation,
      );
      final events = await request.stream(profile, 'not-persisted', [
        {'role': 'user', 'content': 'not-stored-text'},
      ]).toList();
      expect(events.last.usage, 360);
      final rows = await store.usageAttempts();
      expect(rows.map((r) => r.reportedInput), [200, 100]);
      expect(rows.map((r) => r.reportedOutput), [40, 20]);
      expect(rows.map((r) => r.reportedCachedInput), [null, 60]);
      expect(rows.map((r) => r.approximateCharge!.display), [
        '0.000520 CNY',
        '0.000260 CNY',
      ]);
      final totals = await store.usageTotals();
      expect(totals.reportedInputTokens, 300);
      expect(totals.reportedOutputTokens, 60);
      expect(totals.inputReportedAttempts, 2);
      expect(totals.reportedTokens, 360);
      expect(
        (await store.usageCosts()).currencies.single.amount.display,
        '0.000780 CNY',
      );
      await AiRepository(store).saveProfile(
        ApiProfile.fromJson({
          ...profile.toJson(),
          'pricing': const ApiPricing(
            model: 'm',
            currency: 'USD',
            inputMicroPerMillion: 999000000,
            outputMicroPerMillion: 999000000,
          ).toJson(),
        }),
      );
      expect(
        (await store.usageCosts()).currencies.single.amount.currency,
        'CNY',
      );
      final raw = jsonEncode(
        (await store.customSelect('SELECT * FROM ai_usage_attempts').get())
            .map((r) => r.data)
            .toList(),
      );
      expect(raw, isNot(contains('not-persisted')));
      expect(raw, isNot(contains('not-stored-text')));
    } finally {
      await store.close();
    }
  });

  test('bounded cost batches retain currencies and exclude partial or unpriced records', () async {
    final store = ReaderStore.forTest(NativeDatabase.memory());
    try {
      final book = await store.addBook('批量', '/synthetic.txt');
      for (var n = 0; n < 260; n++) {
        final price = ApiPricing(
          model: 'm',
          currency: n.isEven ? 'CNY' : 'USD',
          inputMicroPerMillion: 2000000,
          outputMicroPerMillion: 3000000,
        );
        final row = await store.beginUsageAttempt(
          bookId: book,
          callId: 'test-$n',
          attempt: 1,
          task: 'analysis',
          profileId: 'p',
          profileName: '测试',
          model: 'm',
          inputBytes: 6,
          messageCount: 1,
          outputLimit: 128,
          pricing: price,
        );
        await store.updateUsageAttempt(
          row,
          outputBytes: 3,
          reportedInput: 100,
          reportedOutput: n == 259 ? null : 20,
          state: 'complete',
        );
      }
      final costs = await store.usageCosts(bookId: book);
      expect(costs.pricedAttempts, 259);
      expect(costs.currencies.map((c) => c.amount.currency), ['CNY', 'USD']);
      expect(costs.currencies.map((c) => c.attempts), [130, 129]);
      expect(costs.currencies.first.amount.display, '0.033800 CNY');
      expect(
        (await store.usageCosts(
          filter: const AiUsageFilter(task: 'explanation'),
        )).pricedAttempts,
        0,
      );
      expect(
        (await store.usageCosts(filter: const AiUsageFilter(afterId: 258)))
            .pricedAttempts,
        1,
      );
    } finally {
      await store.close();
    }
  });

  test('schema19 upgrade keeps old unknown counts and backup retains new immutable pricing', () async {
    final root = await Directory.systemTemp.createTemp('bandu-usage-v033-');
    final file = File('${root.path}/reader.sqlite');
    var store = ReaderStore(file);
    try {
      final original = File('${root.path}/originals/book.txt');
      await original.parent.create(recursive: true);
      await original.writeAsString('合成样本');
      final book = await store.addBook('兼容', original.path);
      await store.addBlocks(book, [const TextBlock(0, 0, '合成样本')]);
      await store.setState(book, 'ready');
      final row = await store.beginUsageAttempt(
        bookId: book,
        callId: 'old',
        attempt: 1,
        task: 'explanation',
        profileId: 'p',
        profileName: '旧接口',
        model: 'm',
        inputBytes: 6,
        messageCount: 1,
        outputLimit: 128,
      );
      await store.updateUsageAttempt(
        row,
        outputBytes: 3,
        reportedTotal: 20,
        state: 'complete',
      );
      await store.close();
      final legacy = sql.sqlite3.open(file.path);
      try {
        removeFutureFixtureTables(legacy, 19);
        legacy.execute('PRAGMA user_version=19');
      } finally {
        legacy.close();
      }
      store = ReaderStore(file);
      final old = (await store.usageAttempts()).single;
      expect(old.reportedTotal, 20);
      expect(old.reportedInput, isNull);
      expect(old.pricing, isNull);
      final next = await store.beginUsageAttempt(
        bookId: book,
        callId: 'new',
        attempt: 1,
        task: 'explanation',
        profileId: 'p',
        profileName: '新接口',
        model: 'm',
        inputBytes: 6,
        messageCount: 1,
        outputLimit: 128,
        pricing: pricing,
      );
      await store.updateUsageAttempt(
        next,
        outputBytes: 3,
        reportedTotal: 120,
        reportedInput: 100,
        reportedOutput: 20,
        reportedCachedInput: 60,
        state: 'complete',
      );
      final service = LibraryBackup(store, root, root);
      final archive = await service.create(
        Directory('${root.path}/.maintenance/backup'),
      );
      final preview = await service.inspect(archive);
      final restored = ReaderStore(File('${preview.directory}/reader.sqlite'));
      try {
        final rows = await restored.usageAttempts();
        expect(rows.first.pricing!.toJson(), pricing.toJson());
        expect(rows.first.reportedCachedInput, 60);
        expect(rows.last.reportedInput, isNull);
        expect((await restored.usageCosts()).pricedAttempts, 1);
      } finally {
        await restored.close();
      }
    } finally {
      await store.close();
      await root.delete(recursive: true);
    }
  });
}
