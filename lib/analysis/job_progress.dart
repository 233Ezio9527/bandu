import 'package:drift/drift.dart' show Variable;

import '../data/reader_store.dart';
import 'estimate.dart';

class AnalysisJobProgress {
  const AnalysisJobProgress({
    required this.jobId,
    required this.usage,
    required this.valid,
    required this.prepared,
    required this.segments,
    required this.plannedSegments,
    required this.completeSegments,
    required this.skippedSegments,
    required this.failedSegments,
    required this.runningSegments,
    required this.pendingSegments,
    required this.reusedSegments,
    required this.completedChapters,
    required this.partialChapters,
    required this.totalChapters,
    required this.failedAttempts,
    required this.retriedAttempts,
    required this.cancelledAttempts,
    required this.interruptedAttempts,
    required this.unfinishedRequests,
    required this.remainingInput,
    required this.remainingOutput,
    required this.remainingUnavailableReason,
  });

  final int jobId;
  final AiUsageTotals usage;
  final bool valid, prepared;
  final int segments,
      plannedSegments,
      completeSegments,
      skippedSegments,
      failedSegments,
      runningSegments,
      pendingSegments,
      reusedSegments,
      completedChapters,
      partialChapters,
      totalChapters,
      failedAttempts,
      retriedAttempts,
      cancelledAttempts,
      interruptedAttempts,
      unfinishedRequests;

  /// Original per-request averages projected over unfinished packets. A running
  /// packet is counted in full; a failed packet counts one manual retry. Extra
  /// retries are excluded. Provider-reported usage is never subtracted here.
  final TokenEstimate? remainingInput, remainingOutput;
  final String? remainingUnavailableReason;
}

// Only scalar metadata reaches Dart. A complete segment needs a retained,
// complete output; the newest such version determines whether it was reused.
const _segments = '''WITH progress_segments AS (
  SELECT s.id,s.start,s.end,s.status,
    (SELECT o.id FROM analysis_outputs o
      WHERE o.segment_id=s.id AND o.status='complete'
      AND NOT EXISTS (SELECT 1 FROM removed_generated r
        WHERE r.kind='analysis_output' AND r.row_id=o.id)
      ORDER BY o.id DESC LIMIT 1) output_id
  FROM analysis_segments s WHERE s.job_id=?
)''';

Future<AnalysisJobProgress> loadAnalysisJobProgress(
  ReaderStore store,
  StoredAnalysisJob job,
) => store.transaction(() async {
  final current = await store.analysisJob(job.id);
  final source = current ?? job;
  final options = await store.analysisOptions(source.bookId);
  final removed = await store.sourceRemoved(source.bookId);
  final exists =
      (await store
              .customSelect(
                'SELECT COUNT(*) n FROM books WHERE id=?',
                variables: [Variable(source.bookId)],
              )
              .getSingle())
          .read<int>('n') ==
      1;
  final valid =
      current != null &&
      source.status != 'stale' &&
      options.revision == source.revision &&
      !removed &&
      exists;
  final counts = await store
      .customSelect(
        '''$_segments
    SELECT COUNT(*) segments,
    COALESCE(SUM(CASE WHEN status='complete' AND output_id IS NOT NULL THEN 1 ELSE 0 END),0) complete,
    COALESCE(SUM(CASE WHEN status='skipped' THEN 1 ELSE 0 END),0) skipped,
    COALESCE(SUM(CASE WHEN status='failed' THEN 1 ELSE 0 END),0) failed,
    COALESCE(SUM(CASE WHEN status='running' THEN 1 ELSE 0 END),0) running,
    COALESCE(SUM(CASE WHEN status IN ('pending','eligible') THEN 1 ELSE 0 END),0) pending,
    COALESCE(SUM(CASE WHEN status='complete' AND output_id IS NOT NULL
      AND (SELECT reused_from FROM analysis_outputs WHERE id=output_id) IS NOT NULL THEN 1 ELSE 0 END),0) reused,
    COALESCE(SUM(CASE WHEN status<>'skipped' THEN 1 ELSE 0 END),0) requests,
    COALESCE(SUM(CASE WHEN status<>'skipped' AND
      (status<>'complete' OR output_id IS NULL) THEN 1 ELSE 0 END),0) unfinished,
    COALESCE(SUM(CASE WHEN status='complete' AND output_id IS NULL THEN 1 ELSE 0 END),0) missing
    FROM progress_segments''',
        variables: [Variable(source.id)],
      )
      .getSingle();

  // Sweep interval endpoints in SQLite. Prefix lengths give each chapter's
  // exact union coverage, including gaps, overlaps and cross-chapter packets,
  // without a chapter-by-segment scan or loading either list into Dart.
  final chapters = await store
      .customSelect(
        '''$_segments,
    covered AS (
      SELECT start,end FROM progress_segments
      WHERE status='skipped' OR (status='complete' AND output_id IS NOT NULL)
    ), current_chapters AS (
      SELECT ordinal,start,end FROM chapters WHERE book_id=? AND end>start
    ), events AS (
      SELECT start position,1 delta FROM covered
      UNION ALL SELECT end,-1 FROM covered
      UNION ALL SELECT start,0 FROM current_chapters
      UNION ALL SELECT end,0 FROM current_chapters
    ), points AS (
      SELECT position,SUM(delta) delta FROM events GROUP BY position
    ), levels AS (
      SELECT position,SUM(delta) OVER (ORDER BY position) active FROM points
    ), spans AS (
      SELECT position,active,LEAD(position) OVER (ORDER BY position) next FROM levels
    ), prefixes AS (
      SELECT position,COALESCE(SUM(CASE WHEN active>0 THEN next-position ELSE 0 END)
        OVER (ORDER BY position ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING),0) units
      FROM spans
    ), chapter_progress AS (
      SELECT c.end-c.start size,z.units-a.units covered
      FROM current_chapters c JOIN prefixes a ON a.position=c.start
      JOIN prefixes z ON z.position=c.end
    )
    SELECT COUNT(*) total,
      COALESCE(SUM(CASE WHEN covered>=size THEN 1 ELSE 0 END),0) complete,
      COALESCE(SUM(CASE WHEN covered>0 AND covered<size THEN 1 ELSE 0 END),0) partial
    FROM chapter_progress''',
        variables: [Variable(source.id), Variable(source.bookId)],
      )
      .getSingle();
  final usage = await store.usageTotals(
    filter: AiUsageFilter(analysisJobId: source.id),
  );
  final attempts = await store.analysisAttemptStates(source.id);
  final segments = counts.read<int>('segments');
  final prepared =
      current?.prepared == true && segments == source.totalSegments;
  final unfinished = counts.read<int>('unfinished');
  TokenEstimate? remainingInput, remainingOutput;
  String? reason;
  if (current == null || !exists) {
    reason = '解析任务或原书已不存在，无法估算剩余用量';
  } else if (removed) {
    reason = '原文已清理，无法估算剩余用量';
  } else if (!valid) {
    reason = '解析依据已变化，请重新准备后估算剩余用量';
  } else if (!prepared) {
    reason = '分段准备尚未完整，无法估算剩余用量';
  } else if (counts.read<int>('missing') > 0) {
    reason = '部分已完成分段的成果已清理或缺失，需修复后再估算';
  } else {
    final estimate = source.estimate;
    final requests = estimate['requests'];
    final input = _range(estimate['input']);
    final output = _range(estimate['output']);
    final packets = estimate['packets'];
    if (requests is! int ||
        requests < 0 ||
        input == null ||
        output == null ||
        (packets != null && (packets is! int || packets != segments)) ||
        requests != counts.read<int>('requests') ||
        unfinished > requests ||
        (requests == 0 && (input.high != 0 || output.high != 0)) ||
        (requests > 0 && (input.high == 0 || output.high == 0))) {
      reason = '原任务估算缺失、无效或与分段请求数不一致，请重新估算';
    } else if (requests == 0) {
      remainingInput = const TokenEstimate(0, 0);
      remainingOutput = const TokenEstimate(0, 0);
    } else {
      remainingInput = _remaining(input, unfinished, requests);
      remainingOutput = _remaining(output, unfinished, requests);
    }
  }
  return AnalysisJobProgress(
    jobId: source.id,
    usage: usage,
    valid: valid,
    prepared: prepared,
    segments: segments,
    plannedSegments: source.totalSegments,
    completeSegments: counts.read<int>('complete'),
    skippedSegments: counts.read<int>('skipped'),
    failedSegments: counts.read<int>('failed'),
    runningSegments: counts.read<int>('running'),
    pendingSegments: counts.read<int>('pending'),
    reusedSegments: counts.read<int>('reused'),
    completedChapters: chapters.read<int>('complete'),
    partialChapters: chapters.read<int>('partial'),
    totalChapters: chapters.read<int>('total'),
    failedAttempts: attempts.failed,
    retriedAttempts: attempts.retried,
    cancelledAttempts: attempts.cancelled,
    interruptedAttempts: attempts.interrupted,
    unfinishedRequests: unfinished,
    remainingInput: remainingInput,
    remainingOutput: remainingOutput,
    remainingUnavailableReason: reason,
  );
});

TokenEstimate? _range(Object? value) {
  if (value is! Map) return null;
  final low = value['low'], high = value['high'];
  if (low is! int || high is! int || low < 0 || high < low) return null;
  return TokenEstimate(low, high);
}

TokenEstimate _remaining(TokenEstimate original, int count, int requests) {
  final denominator = BigInt.from(requests);
  final numerator = BigInt.from(count);
  return TokenEstimate(
    (BigInt.from(original.low) * numerator ~/ denominator).toInt(),
    ((BigInt.from(original.high) * numerator + denominator - BigInt.one) ~/
            denominator)
        .toInt(),
  );
}
