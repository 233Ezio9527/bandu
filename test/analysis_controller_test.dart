import 'dart:async';
import 'dart:convert';

import 'package:bandu_reader/ai/chat_client.dart';
import 'package:bandu_reader/ai/key_vault.dart';
import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/pricing.dart';
import 'package:bandu_reader/ai/task_routes.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/ai/work_coordinator.dart';
import 'package:bandu_reader/analysis/controller.dart';
import 'package:bandu_reader/analysis/as_read_planner.dart';
import 'package:bandu_reader/core/epub_source.dart';
import 'package:bandu_reader/core/read_scope.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/core/text_filter_policy.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

class _Vault implements KeyVault {
  @override
  Future<String?> read(String id) async => 'offline-only';
  @override
  Future<void> write(String id, String value) async {}
  @override
  Future<void> delete(String id) async {}
}

class _Mock extends ChatRequest {
  _Mock(this.run);
  final Future<String> Function(List<Map<String, String>>) run;
  @override
  Stream<ChatEvent> stream(
    ApiProfile profile,
    String key,
    List<Map<String, String>> messages, {
    Uri? testEndpoint,
  }) async* {
    final result = await run(messages);
    yield ChatEvent(text: result, finish: 'stop', usage: 27);
  }
}

void main() {
  late ReaderStore store;
  late AnalysisController controller;
  late AiWorkCoordinator coordinator;
  late int book, calls;
  Future<String> Function(List<Map<String, String>>)? respond;
  final sent = <String>[];
  const first = '小明见到小红。', second = '小狗跑过桥。', text = first + second;
  setUp(() async {
    calls = 0;
    sent.clear();
    respond = null;
    store = ReaderStore.forTest(NativeDatabase.memory());
    book = await store.addBook('离线样本', '/mock.txt');
    await store.addBlocks(book, [const TextBlock(0, 0, text)]);
    await store.addChapters(book, [
      ChapterEntry('一', '', 0, first.length),
      ChapterEntry('二', '', first.length, text.length),
    ]);
    await store.setState(book, 'ready');
    final repository = AiRepository(store);
    await repository.saveProfile(
      const ApiProfile(
        id: 'p',
        name: '离线',
        baseUrl: 'https://example.invalid',
        model: 'm',
        isDefault: true,
        retries: 0,
        maxTokens: 128,
      ),
    );
    coordinator = AiWorkCoordinator();
    controller = AnalysisController(
      repository,
      _Vault(),
      coordinator: coordinator,
      asReadDelay: Duration.zero,
      requestFactory: () => _Mock((messages) async {
        calls++;
        sent.add(messages.last['content']!);
        return respond != null
            ? await respond!(messages)
            : jsonEncode({'summary': '本段发生了事情', 'facts': []});
      }),
    );
  });
  tearDown(() async {
    controller.pause(immediately: true);
    await controller.waitForIdle();
    controller.dispose();
    await store.close();
  });
  Future<int> prepared(String mode, {int limit = 0}) async {
    final estimate = await controller.estimate(book);
    return controller.prepare(estimate, mode: mode, tokenLimit: limit);
  }

  Future<void> settleReading() async {
    controller.readingChanged(
      AnalysisReadingView(
        bookId: book,
        position: text.length,
        visible: const [],
        active: true,
        idle: true,
      ),
    );
    await Future<void>.delayed(Duration.zero);
    await controller.waitForIdle();
  }

  test('starting task exposes its source job before async preparation and honours pause before dispatch', () async {
    final job = await prepared('full');
    final running = controller.start(job);
    expect(controller.startingJobId, job);
    controller.pause(immediately: true);
    await expectLater(running, throwsStateError);
    expect(controller.startingJobId, isNull);
    expect(calls, 0);
    await controller.start(job);
    expect(controller.startingJobId, isNull);
    expect(calls, 2);
  });

  test('manual price updates change offline estimates and preserve reusable analysis', () async {
    final firstJob = await prepared('full');
    await controller.start(firstJob);
    expect(calls, 2);
    final repository = AiRepository(store);
    final original = (await repository.profiles()).single;
    expect((await controller.estimate(book)).approximateCost, isNull);
    final priced = ApiProfile.fromJson({
      ...original.toJson(),
      'pricing': const ApiPricing(
        model: 'm',
        currency: 'CNY',
        inputMicroPerMillion: 2000000,
        outputMicroPerMillion: 3000000,
      ).toJson(),
    });
    await repository.saveProfile(priced);
    final estimate = await controller.estimate(book);
    expect(estimate.approximateCost, isNotNull);
    expect(estimate.approximateCost!.currency, 'CNY');
    expect(estimate.pricing!.model, 'm');
    expect(calls, 2);
    final nextJob = await controller.prepare(estimate, mode: 'full');
    await controller.start(nextJob);
    expect(
      calls,
      2,
      reason: 'Editing local prices must not buy identical analysis again',
    );
    expect((await store.analysisProgress(nextJob)).complete, 2);
    expect((await store.usageTotals()).attempts, 2);
  });

  test('analysis task prompt reaches the request without changing strict source boundaries', () async {
    await AiRepository(store).saveSettings(
      book,
      const CompanionSettings(
        profileId: 'p',
        prompt: '共同偏好标记',
        taskPrompts: {AiTask.analysis: '解析偏好标记', AiTask.deepReport: '报告专属标记'},
      ),
    );
    await store.markRead(book, [const SourceRange(0, first.length)]);
    final job = await prepared('asRead');
    await controller.start(job);
    await settleReading();
    expect(sent.single, contains('共同偏好标记'));
    expect(sent.single, contains('解析偏好标记'));
    expect(sent.single, isNot(contains('报告专属标记')));
    expect(sent.single, contains(first));
    expect(sent.single, isNot(contains(second)));
    expect((await store.analysisProgress(job)).complete, 1);
  });
  test('estimate and preparation are offline; as-read handles later chapter without reading the gap', () async {
    final job = await prepared('asRead');
    expect(calls, 0);
    expect((await store.usageTotals()).attempts, 0);
    await store.markRead(book, [SourceRange(first.length, text.length)]);
    await controller.start(job);
    await settleReading();
    expect(calls, 1);
    expect(sent.single, contains(second));
    expect(sent.single, isNot(contains(first)));
    expect((await store.analysisProgress(job)).complete, 1);
    expect((await store.analysisJob(job))!.status, 'waiting');
    expect(await store.readRanges(book, 0, text.length), [
      SourceRange(first.length, text.length),
    ]);
    await store.markRead(book, [SourceRange(0, first.length)]);
    await controller.readChanged(book, [SourceRange(0, first.length)]);
    await settleReading();
    expect(calls, 2);
    expect((await store.analysisJob(job))!.status, 'complete');
  });

  test(
    'manual revision rebuild reuses only unchanged filtered packets',
    () async {
      final oldJob = await prepared('full');
      await controller.start(oldJob);
      expect(calls, 2);
      await store.saveTextFilters(book, [const TextFilterRule('小明')]);
      expect((await store.analysisJob(oldJob))!.status, 'stale');
      expect(calls, 2, reason: 'saving a filter must not initiate parsing');
      final nextJob = await prepared('full');
      await controller.start(nextJob);
      expect(
        calls,
        3,
        reason: 'only the changed first packet needs an API call',
      );
      expect((await store.analysisProgress(nextJob)).complete, 2);
      expect(
        (await store.usageTotals(filter: AiUsageFilter(analysisJobId: nextJob)))
            .attempts,
        1,
      );
      final reused = await store.customSelect(
        '''SELECT s.start,o.reused_from,o.usage
      FROM analysis_outputs o JOIN analysis_segments s ON s.id=o.segment_id
      WHERE s.job_id=$nextJob AND o.reused_from IS NOT NULL''',
      ).get();
      expect(reused, hasLength(1));
      expect(reused.single.read<int>('start'), first.length);
      expect(reused.single.readNullable<int>('usage'), isNull);
      expect((await store.analysisJob(oldJob))!.status, 'stale');
      expect(await store.readRanges(book, 0, text.length), isEmpty);
      await store.saveTextFilters(book, const []);
      await controller.start(await prepared('full'));
      expect(
        calls,
        3,
        reason:
            'restoring the exact input can reuse an older immutable version',
      );
    },
  );

  test('an unrelated filter revision reuses all packets, but as-read never gains permission', () async {
    await controller.start(await prepared('full'));
    expect(calls, 2);
    await store.saveTextFilters(book, [const TextFilterRule('不存在的广告')]);
    await controller.start(await prepared('full', limit: 1));
    expect(calls, 2);
    final readJob = await prepared('asRead');
    await controller.start(readJob);
    await settleReading();
    expect((await store.analysisProgress(readJob)).complete, 0);
    expect((await store.analysisJob(readJob))!.status, 'waiting');
    expect(calls, 2);
  });

  test(
    'changed chapter packet boundaries require new analysis inputs',
    () async {
      await controller.start(await prepared('full'));
      await store.customStatement('DELETE FROM chapters WHERE book_id=?', [
        book,
      ]);
      await store.addChapters(book, [ChapterEntry('合并', '', 0, text.length)]);
      await store.invalidateAnalysis(book);
      final newJob = await prepared('full');
      await controller.start(newJob);
      expect(calls, 3);
      expect((await store.analysisProgress(newJob)).complete, 1);
      expect(
        (await store.usageTotals(filter: AiUsageFilter(analysisJobId: newJob)))
            .attempts,
        1,
      );
    },
  );

  test('explicit full parsing preserves unread state; completed jobs never generate again on reopen', () async {
    final job = await prepared('full');
    await controller.start(job);
    expect(calls, 2);
    expect(await store.readRanges(book, 0, text.length), isEmpty);
    expect((await store.analysisProgress(job)).complete, 2);
    await store.recoverAnalysisTasks();
    expect(calls, 2);
    await controller.start(job, retryFailed: true);
    expect(calls, 2);
  });

  test('manual supplement reuses identical completed packets without new calls or usage', () async {
    final firstJob = await prepared('full');
    await controller.start(firstJob);
    expect(calls, 2);
    final secondJob = await prepared('full', limit: 1);
    await controller.start(secondJob);
    expect(calls, 2);
    expect((await store.analysisProgress(secondJob)).complete, 2);
    expect(
      (await store.usageTotals(filter: AiUsageFilter(analysisJobId: secondJob)))
          .attempts,
      0,
    );
    final reused = await store
        .customSelect(
          'SELECT reused_from,usage FROM analysis_outputs WHERE reused_from IS NOT NULL',
        )
        .get();
    expect(reused, hasLength(2));
    expect(reused.every((r) => r.readNullable<int>('usage') == null), true);
    await controller.repository.saveSettings(
      book,
      const CompanionSettings(profileId: 'p', prompt: '另一个关注方向'),
    );
    await controller.start(await prepared('full'));
    expect(
      calls,
      4,
      reason: 'changed prompt must never silently reuse stale interpretation',
    );
  });

  test('run cap checks before the next ledger attempt and counts only its own task', () async {
    final job = await prepared('full', limit: 1);
    await controller.start(job);
    expect(calls, 1);
    expect(
      (await store.usageTotals(filter: AiUsageFilter(analysisJobId: job)))
          .attempts,
      1,
    );
    expect((await store.analysisJob(job))!.status, 'paused');
    expect(controller.notice, contains('上限'));
  });

  test('invalid result remains as an old version; manual retry creates a separate validated output', () async {
    var invalid = true;
    respond = (_) async =>
        invalid ? '不合规 JSON' : jsonEncode({'summary': '摘要', 'facts': []});
    final job = await prepared('full');
    await controller.start(job);
    expect((await store.analysisProgress(job)).failed, 1);
    final segment =
        (await store
                .customSelect(
                  'SELECT id FROM analysis_segments ORDER BY id LIMIT 1',
                )
                .getSingle())
            .read<int>('id');
    expect((await store.analysisOutputs(segment)).single.content, '不合规 JSON');
    invalid = false;
    await controller.start(job, retryFailed: true);
    expect((await store.analysisOutputs(segment)).map((o) => o.status), [
      'complete',
      'failed',
    ]);
    expect((await store.analysisProgress(job)).complete, 2);
  });

  test('both maximum book and analysis prompts fit the combined focus without paid work', () async {
    await controller.repository.saveSettings(
      book,
      CompanionSettings(profileId: 'p', prompt: 'A' * 4000),
    );
    await store.saveAnalysisOptions(book, 'asRead', 'B' * 4000);
    final estimate = await controller.estimate(book);
    final job = await controller.prepare(estimate, mode: 'asRead');
    expect((await store.analysisJob(job))!.focus.length, 8001);
    expect(calls, 0);
    expect((await store.usageTotals()).attempts, 0);
  });

  test('queued cancellation sends no transport or ledger entry', () async {
    final job = await prepared('full');
    final lease = await coordinator.acquire();
    final run = controller.start(job);
    for (var i = 0; i < 100 && controller.partial.isEmpty; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 2));
      if ((await store
                  .customSelect('SELECT COUNT(*) n FROM analysis_outputs')
                  .getSingle())
              .read<int>('n') >
          0) {
        break;
      }
    }
    controller.pause(immediately: true);
    lease.release();
    await run;
    expect(calls, 0);
    expect((await store.usageTotals()).attempts, 0);
    expect((await store.analysisJob(job))!.status, 'paused');
  });

  test('filter revision changing during generation keeps output but applies no facts', () async {
    respond = (_) async {
      await store.saveTextFilters(book, [const TextFilterRule('广告')]);
      return jsonEncode({'summary': '不能应用', 'facts': []});
    };
    final job = await prepared('full');
    await controller.start(job);
    expect(calls, 1);
    expect((await store.analysisJob(job))!.status, 'stale');
    expect((await store.analysisProgress(job)).complete, 0);
    expect(
      (await store
              .customSelect('SELECT COUNT(*) n FROM analysis_facts')
              .getSingle())
          .read<int>('n'),
      0,
    );
    expect(
      (await store
              .customSelect('SELECT content FROM analysis_outputs')
              .getSingle())
          .read<String>('content'),
      contains('不能应用'),
    );
  });
}
