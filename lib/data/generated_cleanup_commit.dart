import 'package:drift/drift.dart';

import 'cleanup_references.dart';
import 'content_removal_schema.dart';
import 'generated_cleanup.dart';
import 'reader_store.dart';

class GeneratedCleanupReceipt {
  const GeneratedCleanupReceipt(
    this.keys,
    this.payloadBytes,
    this.previewSignature,
  );
  final List<String> keys;
  final int payloadBytes;
  final String previewSignature;
}

/// Mutates only the explicitly reviewed generated payloads and derived caches.
/// Source rows, personal notes, excerpts, manual edits, drafts and usage stay.
class GeneratedCleanupCommitter {
  GeneratedCleanupCommitter(this.cleanup, {required this.available});
  final GeneratedCleanup cleanup;
  final bool Function() available;
  ReaderStore get store => cleanup.store;

  Future<void> _idle() async {
    final busy = await store.customSelect(
      '''SELECT 1 FROM ai_explanations WHERE status IN ('running','queued')
      UNION ALL SELECT 1 FROM idea_runs WHERE status='running'
      UNION ALL SELECT 1 FROM analysis_jobs WHERE status IN ('running','preparing')
      UNION ALL SELECT 1 FROM analysis_outputs WHERE status='running'
      UNION ALL SELECT 1 FROM reports WHERE status IN ('running','preparing')
      UNION ALL SELECT 1 FROM report_versions WHERE status='running' LIMIT 1''',
    ).getSingleOrNull();
    if (busy != null) {
      throw StateError('请先完成或停止所有 AI、解析和报告任务再清理');
    }
  }

  Future<GeneratedCleanupReceipt> commit(
    GeneratedCleanupPreview preview, {
    bool Function()? cancelled,
    void Function(int processed, int total)? onProgress,
  }) async {
    void active() {
      if (!available() || (cancelled?.call() ?? false)) {
        throw StateError('清理已取消或应用已离开前台');
      }
    }

    active();
    final receipt = await store.transaction(() async {
      active();
      await _idle();
      await preview.requireCurrent(cleanup);
      if (preview.selection.any((s) => s.entry.payloadBytes <= 0)) {
        throw StateError('所选项没有可清理内容，请刷新列表');
      }
      final now = DateTime.now().toUtc().toIso8601String();
      var done = 0;
      for (final snapshot in preview.selection) {
        active();
        final entry = snapshot.entry,
            shape = generatedRemovalShapes[snapshot.entry.kind]!;
        if (entry.kind == 'analysis_output') {
          await store.removeAnalysisOutputIndex(entry.id);
          await store.customStatement(
            'DELETE FROM analysis_facts WHERE output_id=?',
            [entry.id],
          );
        }
        final timed =
            entry.kind == 'analysis_output' || entry.kind == 'report_version';
        final changed = await store.customUpdate(
          '''UPDATE ${shape.table} SET
          ${shape.payload.keys.map((name) => '$name=?').join(',')},status='paused',error=?${timed ? ',updated=?' : ''}
          WHERE id=? AND status NOT IN ('running','queued')''',
          variables: [
            ...shape.payload.values.map(Variable.new),
            const Variable('已手动清理生成正文；个人点子、摘录和整理稿保留'),
            if (timed) Variable(now),
            Variable(entry.id),
          ],
        );
        if (changed != 1) throw StateError('成果已变化，清理未提交，请重新预览');
        active();
        await store.customStatement(
          'INSERT INTO removed_generated(kind,row_id,book_id,preview_sha256,payload_bytes,removed) VALUES(?,?,?,?,?,?)',
          [
            entry.kind,
            entry.id,
            entry.bookId,
            preview.signature,
            entry.payloadBytes,
            now,
          ],
        );
        if (entry.kind == 'analysis_output' && entry.status == 'complete') {
          await _analysisDependencies(entry.id, now);
        } else if (entry.kind == 'report_version' &&
            entry.status == 'complete') {
          await _reportDependencies(entry.id, now);
        }
        done++;
        onProgress?.call(done, preview.selection.length);
      }
      active();
      return GeneratedCleanupReceipt(
        List.unmodifiable(preview.selection.map((s) => s.entry.key)),
        preview.payloadBytes,
        preview.signature,
      );
    });
    store.notifyGeneratedRemovals({
      for (final snapshot in preview.selection)
        (snapshot.entry.kind, snapshot.entry.id),
    });
    return receipt;
  }

  Future<void> _analysisDependencies(int output, String now) async {
    await store.customStatement(
      '''UPDATE reports SET status='stale',error=?,updated=? WHERE id IN (
      SELECT n.report_id FROM report_inputs i JOIN report_nodes n ON n.id=i.node_id WHERE i.output_id=?)''',
      ['部分解析资料已手动清理；旧报告保留，请手动准备新报告', now, output],
    );
    final owner = await store
        .customSelect(
          '''SELECT s.id segment,s.job_id FROM analysis_outputs o
      JOIN analysis_segments s ON s.id=o.segment_id WHERE o.id=? AND NOT EXISTS (
        SELECT 1 FROM analysis_outputs remaining WHERE remaining.segment_id=s.id AND remaining.status='complete')''',
          variables: [Variable(output)],
        )
        .getSingleOrNull();
    if (owner == null) return;
    await store.customStatement(
      "UPDATE analysis_segments SET status='failed' WHERE id=?",
      [owner.read<int>('segment')],
    );
    await store.customStatement(
      "UPDATE analysis_jobs SET status='stale',error=?,updated=? WHERE id=?",
      ['部分解析结果已手动清理，请手动开始新解析；其余成果保留', now, owner.read<int>('job_id')],
    );
  }

  Future<void> _reportDependencies(int version, String now) async {
    final owner = await store
        .customSelect(
          '''SELECT n.id node,n.report_id FROM report_versions v
      JOIN report_nodes n ON n.id=v.node_id WHERE v.id=? AND NOT EXISTS (
        SELECT 1 FROM report_versions remaining WHERE remaining.node_id=n.id AND remaining.status='complete')''',
          variables: [Variable(version)],
        )
        .getSingleOrNull();
    if (owner == null) return;
    await store.customStatement(
      '''WITH RECURSIVE affected(id) AS (SELECT ? UNION SELECT e.parent_id FROM report_edges e JOIN affected a ON e.child_id=a.id)
      UPDATE report_nodes SET status='failed' WHERE id IN (SELECT id FROM affected)''',
      [owner.read<int>('node')],
    );
    await store.customStatement(
      "UPDATE reports SET status='stale',error=?,updated=? WHERE id=?",
      ['部分报告正文已手动清理；其余版本保留，请手动准备新报告', now, owner.read<int>('report_id')],
    );
  }
}
