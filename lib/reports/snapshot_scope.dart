import 'dart:convert';

import 'package:drift/drift.dart' show Variable;

import '../core/read_scope.dart';
import '../data/reader_store.dart';
import 'controller.dart';

/// Completed node metadata only. Current exports select the highest safe
/// subtrees; an unsafe ancestor's summary is never substituted for its leaves.
Future<List<ReportNode>> selectReportExportNodes(
  ReportController controller,
  StoredReport report, {
  required bool currentScopeOnly,
  required bool details,
  required bool spoilersAcknowledged,
  bool Function()? cancelled,
}) async {
  void check() {
    if (cancelled?.call() == true) throw StateError('导出已取消');
  }

  await controller.validateReadingStructure(report);
  if (!currentScopeOnly) {
    await controller.validateForReading(
      report,
      spoilersAcknowledged: spoilersAcknowledged,
    );
  }
  final store = controller.store,
      selected = <ReportNode>[],
      selectedIds = <int>{};
  var level = 2147483647, ordinal = -1;
  final highest =
      (await store
              .customSelect(
                'SELECT MAX(level) n FROM report_nodes WHERE report_id=?',
                variables: [Variable(report.id)],
              )
              .getSingle())
          .readNullable<int>('n');
  while (true) {
    check();
    final rows = await store
        .customSelect(
          '''SELECT * FROM report_nodes WHERE report_id=? AND status='complete'
      AND (level<? OR (level=? AND ordinal>?)) ORDER BY level DESC,ordinal LIMIT 20''',
          variables: [
            Variable(report.id),
            Variable(level),
            Variable(level),
            Variable(ordinal),
          ],
        )
        .get();
    if (rows.isEmpty) break;
    final allowed = currentScopeOnly
        ? await controller.readableNodes(report, [
            for (final row in rows) row.read<int>('id'),
          ], spoilersAcknowledged: false)
        : null;
    for (final row in rows) {
      check();
      final node = ReportNode(row);
      level = node.level;
      ordinal = node.ordinal;
      if (allowed != null && !allowed.contains(node.id)) continue;
      if (!details && !currentScopeOnly && node.level != highest) continue;
      if (!details && currentScopeOnly && selectedIds.isNotEmpty) {
        final ancestors = await store
            .customSelect(
              '''WITH RECURSIVE ancestors(id) AS (
          SELECT parent_id FROM report_edges WHERE child_id=?
          UNION SELECT e.parent_id FROM report_edges e JOIN ancestors a ON a.id=e.child_id)
          SELECT id FROM ancestors''',
              variables: [Variable(node.id)],
            )
            .get();
        if (ancestors.any((a) => selectedIds.contains(a.read<int>('id')))) {
          continue;
        }
      }
      selected.add(node);
      selectedIds.add(node.id);
    }
  }
  check();
  await controller.validateReadingStructure((await store.report(report.id))!);
  return selected;
}

Future<({int materials, int units})> reportExportCoverage(
  ReaderStore store,
  List<int> selected,
) async {
  var start = -1, end = -1, id = 0, materials = 0, units = 0;
  SourceRange? pending;
  while (true) {
    final rows = await store
        .customSelect(
          '''WITH RECURSIVE descendants(id) AS (
      SELECT CAST(value AS INTEGER) FROM json_each(?)
      UNION SELECT e.child_id FROM report_edges e JOIN descendants d ON d.id=e.parent_id)
      SELECT o.id,s.start,s.end FROM report_inputs i
      JOIN analysis_outputs o ON o.id=i.output_id JOIN analysis_segments s ON s.id=o.segment_id
      WHERE i.node_id IN (SELECT id FROM descendants) AND (s.start,s.end,o.id)>(?,?,?)
      GROUP BY o.id ORDER BY s.start,s.end,o.id LIMIT 100''',
          variables: [
            Variable(jsonEncode(selected)),
            Variable(start),
            Variable(end),
            Variable(id),
          ],
        )
        .get();
    if (rows.isEmpty) break;
    for (final row in rows) {
      materials++;
      start = row.read<int>('start');
      end = row.read<int>('end');
      id = row.read<int>('id');
      if (pending != null && start <= pending.end) {
        pending = SourceRange(
          pending.start,
          end > pending.end ? end : pending.end,
        );
      } else {
        if (pending != null) units += pending.end - pending.start;
        pending = SourceRange(start, end);
      }
    }
  }
  if (pending != null) units += pending.end - pending.start;
  return (materials: materials, units: units);
}
