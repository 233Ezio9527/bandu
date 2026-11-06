import 'dart:convert';

import 'package:bandu_reader/analysis/job_progress.dart';
import 'package:bandu_reader/core/epub_source.dart';
import 'package:bandu_reader/core/source_fingerprint.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/core/text_filter_policy.dart';
import 'package:bandu_reader/data/cleanup_references.dart';
import 'package:bandu_reader/data/generated_cleanup.dart';
import 'package:bandu_reader/data/generated_cleanup_commit.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart' show Variable;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

const _body = '甲乙丙丁戊己庚辛壬癸子丑寅卯辰巳午未申酉天地玄黄';

class _Plan {
  _Plan(this.book, this.id, this.segments);

  final int book, id;
  final List<StoredAnalysisSegment> segments;
}

void main() {
  late ReaderStore store;
  var nextCall = 0;
  setUp(() {
    store = ReaderStore.forTest(NativeDatabase.memory());
    nextCall = 0;
  });
  tearDown(() => store.close());

  Map<String, dynamic> estimate(int packets, int requests) => {
    'packets': packets,
    'requests': requests,
    'input': {'low': requests == 0 ? 0 : 101, 'high': requests == 0 ? 0 : 205},
    'output': {'low': requests == 0 ? 0 : 303, 'high': requests == 0 ? 0 : 607},
  };

  Future<_Plan> plan({
    int? book,
    String text = _body,
    List<int> boundaries = const [0, 4, 8, 12, 16, 20, 24],
    Set<int> skipped = const {},
    List<ChapterEntry> chapters = const [],
    bool prepared = true,
    int? written,
    Map<String, dynamic>? originalEstimate,
  }) async {
    final owner =
        book ?? await store.addBook('进度样本', '/synthetic-progress.txt');
    if (book == null) {
      await store.addBlocks(owner, [TextBlock(0, 0, text)]);
      await store.setState(owner, 'ready');
      if (skipped.isNotEmpty) {
        await store.saveTextFilters(owner, [
          for (final index in skipped)
            TextFilterRule(
              text.substring(boundaries[index], boundaries[index + 1]),
              ignoreWhitespace: false,
            ),
        ]);
      }
      if (chapters.isNotEmpty) await store.addChapters(owner, chapters);
    }
    final count = boundaries.length - 1;
    final id = await store.createAnalysisJob(
      bookId: owner,
      mode: 'asRead',
      units: text.length,
      revision: (await store.analysisOptions(owner)).revision,
      tokenLimit: 0,
      totalSegments: count,
      focus: '',
      source: {'filterVersion': (await store.filterPolicy(owner)).version},
      estimate: originalEstimate ?? estimate(count, count - skipped.length),
    );
    final drafts = <AnalysisSegmentDraft>[];
    for (var i = 0; i < (written ?? count); i++) {
      final start = boundaries[i], end = boundaries[i + 1];
      int? chapter;
      for (var j = 0; j < chapters.length; j++) {
        if (chapters[j].start <= start && chapters[j].end >= end) chapter = j;
      }
      drafts.add(
        AnalysisSegmentDraft(
          i,
          start,
          end,
          sha256.convert(utf8.encode(text.substring(start, end))).toString(),
          chapterOrdinal: chapter,
          empty: skipped.contains(i),
        ),
      );
    }
    if (drafts.isNotEmpty) await store.appendAnalysisSegments(id, drafts);
    if (prepared) await store.finishAnalysisPreparation(id);
    final rows = await store
        .customSelect(
          'SELECT * FROM analysis_segments WHERE job_id=? ORDER BY ordinal',
          variables: [Variable(id)],
        )
        .get();
    return _Plan(owner, id, [
      for (final row in rows) StoredAnalysisSegment(row),
    ]);
  }

  Future<int> begin(_Plan job, int index) async {
    final segment = job.segments[index];
    final source = await store.selection(job.book, segment.start, segment.end);
    return store.createAnalysisOutput(
      segment.id,
      sha256
          .convert(utf8.encode('input-${source.start}-${source.end}'))
          .toString(),
      {
        'bookId': job.book,
        'start': source.start,
        'end': source.end,
        'text': source.text,
        'hidden': [
          for (final range in source.hidden) [range.start, range.end],
        ],
      },
      {},
      {'focus': ''},
    );
  }

  Future<int> finish(_Plan job, int index, {int? usage}) async {
    final output = await begin(job, index);
    await store.finishAnalysisOutput(
      output,
      '{"summary":"已完成","facts":[]}',
      '已完成',
      [],
      usage: usage,
    );
    return output;
  }

  Future<int> attempt(
    _Plan job,
    String state, {
    String? call,
    int ordinal = 1,
    int? reported,
  }) async {
    final id = await store.beginUsageAttempt(
      bookId: job.book,
      analysisJobId: job.id,
      callId: call ?? 'progress-${nextCall++}',
      attempt: ordinal,
      task: 'analysis',
      profileId: 'fixture',
      profileName: '离线样本',
      model: 'synthetic',
      inputBytes: 60,
      messageCount: 2,
      outputLimit: 2048,
    );
    await store.updateUsageAttempt(
      id,
      outputBytes: state == 'running' ? 0 : 12,
      reportedTotal: reported,
      reportedInput: reported == null ? null : reported - 1,
      reportedOutput: reported == null ? null : 1,
      state: state,
    );
    return id;
  }

  Future<AnalysisJobProgress> progress(_Plan job) async =>
      loadAnalysisJobProgress(store, (await store.analysisJob(job.id))!);

  test('as-read progress counts chapter coverage and remaining packet means independently of reported usage', () async {
    final job = await plan(
      skipped: {5},
      chapters: const [
        ChapterEntry('第一章', '', 0, 8),
        ChapterEntry('第二章', '', 8, 20),
        ChapterEntry('第三章', '', 20, 24),
      ],
    );
    await finish(job, 0, usage: 9000);
    await attempt(job, 'complete', reported: 9000);
    final failed = await begin(job, 1);
    await store.checkpointAnalysisOutput(failed, '失败保留', 'failed');
    final running = await begin(job, 2);
    await store.updateAnalysisSegment(job.segments[3].id, 'eligible');
    var value = await progress(job);
    expect(value.valid, true);
    expect(value.prepared, true);
    expect(value.segments, 6);
    expect(value.plannedSegments, 6);
    expect(value.completeSegments, 1);
    expect(value.skippedSegments, 1);
    expect(value.failedSegments, 1);
    expect(value.runningSegments, 1);
    expect(value.pendingSegments, 2);
    expect(
      value.completedChapters,
      1,
      reason: 'only the fully skipped third chapter is complete',
    );
    expect(
      value.partialChapters,
      1,
      reason: 'one finished packet is not the whole first chapter',
    );
    expect(value.totalChapters, 3);
    expect(value.unfinishedRequests, 4);
    expect(value.remainingInput!.low, 80);
    expect(value.remainingInput!.high, 164);
    expect(value.remainingOutput!.low, 242);
    expect(value.remainingOutput!.high, 486);
    expect(value.remainingUnavailableReason, isNull);
    expect(
      value.usage.reportedTokens,
      9000,
      reason:
          'reported usage is displayed, never subtracted from the projection',
    );

    await finish(job, 1);
    await store.finishAnalysisOutput(running, '{}', '完成', []);
    await finish(job, 3);
    await finish(job, 4);
    value = await progress(job);
    expect(value.completeSegments, 5);
    expect(value.skippedSegments, 1);
    expect(value.completedChapters, 3);
    expect(value.partialChapters, 0);
    expect(value.unfinishedRequests, 0);
    expect(value.remainingInput!.low, 0);
    expect(value.remainingInput!.high, 0);
    expect(value.remainingOutput!.low, 0);
    expect(value.remainingOutput!.high, 0);
    expect(value.usage.attempts, 1);
  });

  test('chapter coverage uses coordinates across boundaries and ignores zero-length chapters', () async {
    final job = await plan(
      text: '甲乙丙丁戊己庚辛壬癸子丑',
      boundaries: [0, 4, 8, 12],
      chapters: const [
        ChapterEntry('跨分段甲', '', 0, 6),
        ChapterEntry('空标题', '', 6, 6),
        ChapterEntry('跨分段乙', '', 6, 12),
      ],
    );
    await finish(job, 1);
    var value = await progress(job);
    expect(value.totalChapters, 2);
    expect(value.completedChapters, 0);
    expect(value.partialChapters, 2);
    await finish(job, 0);
    value = await progress(job);
    expect(value.completedChapters, 1);
    expect(value.partialChapters, 1);
    await finish(job, 2);
    value = await progress(job);
    expect(value.completedChapters, 2);
    expect(value.partialChapters, 0);
  });

  test('job ledger excludes other jobs and retains retry, failure, cancellation and interrupted unknown usage after recovery', () async {
    final job = await plan();
    final other = await plan(book: job.book);
    await attempt(job, 'retried', call: 'one-logical-call', reported: 5);
    await attempt(job, 'failed', call: 'one-logical-call', ordinal: 2);
    await attempt(job, 'cancelled', reported: 2);
    await attempt(job, 'running');
    await attempt(other, 'failed', reported: 999);
    final output = await begin(job, 0);
    await store.checkpointAnalysisOutput(output, '重开前的部分文本', 'running');
    await store.updateAnalysisJob(job.id, 'running');
    final beforeRecovery = (await store.analysisJob(job.id))!;
    await store.recoverUsageAttempts();
    await store.recoverAnalysisTasks();
    final value = await loadAnalysisJobProgress(store, beforeRecovery);
    expect((await store.analysisJob(job.id))!.status, 'paused');
    expect(
      (await store.analysisOutputs(job.segments.first.id)).single.status,
      'paused',
    );
    expect(value.valid, true);
    expect(value.failedSegments, 1);
    expect(value.runningSegments, 0);
    expect(value.unfinishedRequests, 6);
    expect(value.usage.calls, 3);
    expect(value.usage.attempts, 4);
    expect(value.usage.reportedTokens, 7);
    expect(value.usage.reportedAttempts, 2);
    expect(value.usage.unknownAttempts, 2);
    expect(value.usage.estimatedTextMin, greaterThan(0));
    expect(
      value.usage.estimatedTextMax,
      greaterThan(value.usage.estimatedTextMin),
    );
    expect(value.usage.pendingAttempts, 0);
    expect(value.failedAttempts, 1);
    expect(value.retriedAttempts, 1);
    expect(value.cancelledAttempts, 1);
    expect(value.interruptedAttempts, 1);
    expect(value.remainingInput!.low, 101);
    expect(value.remainingOutput!.high, 607);
  });

  test('restored attempt links use the same job attribution as canonical usage totals', () async {
    final original = await plan();
    final restored = await plan();
    final id = await attempt(original, 'failed', reported: 17);
    await store.customStatement(
      'INSERT INTO restored_usage_links(id,attempt_id,book_id,analysis_job_id,report_id) VALUES(?,?,?,?,NULL)',
      [4000, id, restored.book, restored.id],
    );
    final value = await progress(restored);
    expect(value.jobId, restored.id);
    expect(value.usage.attempts, 1);
    expect(value.usage.reportedTokens, 17);
    expect(value.failedAttempts, 1);
    expect(value.retriedAttempts, 0);
    expect((await store.analysisAttemptStates(original.id)).failed, 1);
    expect(
      (await store.usageTotals()).attempts,
      1,
      reason: 'restored ownership does not duplicate the canonical attempt',
    );
  });

  test('reusing outputs completes the new job without borrowing the previous job ledger or output usage', () async {
    final old = await plan();
    for (var i = 0; i < old.segments.length; i++) {
      await finish(old, i, usage: 100);
    }
    await attempt(old, 'complete', reported: 11);
    final next = await plan(book: old.book);
    for (var i = 0; i < next.segments.length; i++) {
      final output = await begin(next, i);
      final segment = next.segments[i];
      final hash = sha256
          .convert(utf8.encode('input-${segment.start}-${segment.end}'))
          .toString();
      expect(await store.reuseAnalysisOutput(output, hash), true);
    }
    final value = await progress(next);
    expect(value.completeSegments, 6);
    expect(value.reusedSegments, 6);
    expect(value.unfinishedRequests, 0);
    expect(value.totalChapters, 0);
    expect(value.usage.attempts, 0);
    expect(value.usage.reportedTokens, 0);
    expect(value.failedAttempts, 0);
    expect(value.remainingInput!.high, 0);
    expect((await progress(old)).usage.reportedTokens, 11);
    expect((await store.usageTotals()).attempts, 1);
    await store.updateAnalysisSegment(next.segments.first.id, 'failed');
    await finish(next, 0, usage: 999);
    final refreshed = await progress(next);
    expect(refreshed.completeSegments, 6);
    expect(
      refreshed.reusedSegments,
      5,
      reason: 'the latest retained complete version determines reuse',
    );
    expect(refreshed.usage.attempts, 0);
  });

  test('incomplete preparation reports written rows separately and has no remaining estimate even with a misleading prepared flag', () async {
    final job = await plan(prepared: false, written: 1);
    var value = await progress(job);
    expect(value.valid, true);
    expect(value.prepared, false);
    expect(value.segments, 1);
    expect(value.plannedSegments, 6);
    expect(value.unfinishedRequests, 1);
    expect(value.remainingInput, isNull);
    expect(value.remainingOutput, isNull);
    expect(value.remainingUnavailableReason, contains('准备'));
    await store.customStatement(
      "UPDATE analysis_jobs SET prepared=1,status='paused' WHERE id=?",
      [job.id],
    );
    value = await progress(job);
    expect(value.prepared, false);
    expect(value.remainingInput, isNull);
    expect(value.remainingUnavailableReason, contains('准备'));
  });

  for (final bad in <Map<String, dynamic>>[
    {},
    {
      'requests': 6,
      'input': {'low': 1, 'high': 2},
    },
    {
      'requests': 6,
      'input': {'low': 2, 'high': 1},
      'output': {'low': 1, 'high': 2},
    },
    {
      'requests': 6,
      'input': {'low': -1, 'high': 2},
      'output': {'low': 1, 'high': 2},
    },
    {
      'requests': 6.0,
      'input': {'low': 1, 'high': 2},
      'output': {'low': 1, 'high': 2},
    },
    {
      'requests': 5,
      'input': {'low': 1, 'high': 2},
      'output': {'low': 1, 'high': 2},
    },
    {
      'packets': 5,
      'requests': 6,
      'input': {'low': 1, 'high': 2},
      'output': {'low': 1, 'high': 2},
    },
  ]) {
    test(
      'old or inconsistent estimate is unavailable: ${jsonEncode(bad)}',
      () async {
        final job = await plan(originalEstimate: bad);
        final value = await progress(job);
        expect(value.prepared, true);
        expect(value.unfinishedRequests, 6);
        expect(value.remainingInput, isNull);
        expect(value.remainingOutput, isNull);
        expect(value.remainingUnavailableReason, contains('估算'));
      },
    );
  }

  test('all-filtered source has zero paid requests and a valid zero remaining estimate', () async {
    final job = await plan(skipped: {0, 1, 2, 3, 4, 5});
    final value = await progress(job);
    expect(value.skippedSegments, 6);
    expect(value.completeSegments, 0);
    expect(value.unfinishedRequests, 0);
    expect(value.remainingInput!.low, 0);
    expect(value.remainingInput!.high, 0);
    expect(value.remainingOutput!.low, 0);
    expect(value.remainingOutput!.high, 0);
    expect(value.remainingUnavailableReason, isNull);
    expect(value.usage.attempts, 0);
  });

  test('missing complete output is repair work, not completed progress or a usable remaining quote', () async {
    final job = await plan();
    final output = await finish(job, 0);
    await store.removeAnalysisOutputIndex(output);
    await store.customStatement('DELETE FROM analysis_outputs WHERE id=?', [
      output,
    ]);
    final value = await progress(job);
    expect(value.valid, true);
    expect(value.completeSegments, 0);
    expect(value.unfinishedRequests, 6);
    expect(value.remainingInput, isNull);
    expect(value.remainingUnavailableReason, contains('缺失'));
  });

  test('generated cleanup removes retained completion while preserving its job ledger', () async {
    final job = await plan();
    final output = await finish(job, 0);
    await attempt(job, 'complete', reported: 23);
    final cleanup = GeneratedCleanup(store);
    final snapshot = await cleanup.inspect(job.book, 'analysis_output', output);
    final preview = await CleanupReferenceScanner(cleanup).scan([snapshot]);
    await GeneratedCleanupCommitter(
      cleanup,
      available: () => true,
    ).commit(preview);
    final value = await progress(job);
    expect(await store.generatedRemoved('analysis_output', output), true);
    expect(value.valid, false);
    expect(value.completeSegments, 0);
    expect(value.reusedSegments, 0);
    expect(value.unfinishedRequests, 6);
    expect(value.usage.reportedTokens, 23);
    expect(value.remainingInput, isNull);
    expect(value.remainingUnavailableReason, isNotNull);
  });

  test('fresh job state invalidates a previously loaded snapshot after a source filter revision', () async {
    final job = await plan();
    await finish(job, 0);
    await attempt(job, 'complete', reported: 31);
    final oldSnapshot = (await store.analysisJob(job.id))!;
    await store.saveTextFilters(job.book, [const TextFilterRule('甲乙')]);
    final value = await loadAnalysisJobProgress(store, oldSnapshot);
    expect(value.valid, false);
    expect(value.usage.reportedTokens, 31);
    expect(value.remainingInput, isNull);
    expect(value.remainingOutput, isNull);
    expect(value.remainingUnavailableReason, contains('依据已变化'));
  });

  test(
    'removed old source keeps usage visible but cannot project remaining work',
    () async {
      final job = await plan();
      await attempt(job, 'failed', reported: 13);
      final bytes = utf8.encode(_body);
      final hash = sha256.convert(bytes).toString();
      await store.saveOriginalFingerprint(
        job.book,
        '旧版.txt',
        'txt',
        SourceFingerprint(hash, bytes.length),
      );
      final current = await store.addBook('新版', '/new-progress.txt');
      const nextText = '新版甲乙丙丁';
      await store.addBlocks(current, [const TextBlock(0, 0, nextText)]);
      await store.setState(current, 'ready');
      await store.saveOriginalFingerprint(
        current,
        '新版.txt',
        'txt',
        SourceFingerprint(
          sha256.convert(utf8.encode(nextText)).toString(),
          utf8.encode(nextText).length,
        ),
      );
      await store.publishSourceVersion(
        await store.sourceUpdateTarget(job.book),
        current,
      );
      await store.transaction(() async {
        await store.customStatement('DELETE FROM blocks WHERE book_id=?', [
          job.book,
        ]);
        await store.customStatement(
          'INSERT INTO removed_sources(book_id,sha256,bytes,units,blocks,removed) VALUES(?,?,?,?,?,?)',
          [
            job.book,
            hash,
            bytes.length,
            _body.length,
            1,
            '2026-10-27T00:00:00Z',
          ],
        );
      });
      final value = await progress(job);
      expect(value.valid, false);
      expect(value.usage.attempts, 1);
      expect(value.usage.reportedTokens, 13);
      expect(value.failedAttempts, 1);
      expect(value.remainingInput, isNull);
      expect(value.remainingUnavailableReason, contains('原文已清理'));
    },
  );
}
