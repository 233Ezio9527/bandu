import 'package:bandu_reader/ai/work_coordinator.dart';
import 'package:bandu_reader/analysis/controller.dart';
import 'package:bandu_reader/data/cleanup_references.dart';
import 'package:bandu_reader/data/generated_cleanup.dart';
import 'package:bandu_reader/data/generated_cleanup_commit.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/reports/controller.dart';
import 'package:drift/drift.dart' show Variable;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

import 'ai_repository_test.dart' show MemoryVault;
import 'helpers/report_access_fixture.dart';

void main() {
  test('cleared report rejects a previously cached complete report and drops controller output without new usage', () async {
    final store = ReaderStore.forTest(NativeDatabase.memory());
    final fixture = await seedReportAccessFixture(store);
    final vault = MemoryVault();
    final coordinator = AiWorkCoordinator();
    final reports = ReportController(
      fixture.repository,
      vault,
      coordinator: coordinator,
      canUse: (_, _) async => true,
    );
    final analysis = AnalysisController(
      fixture.repository,
      vault,
      coordinator: coordinator,
    );
    try {
      final id = await reports.prepare(fixture.book);
      final node = (await store.nextReportNode(id))!;
      final version = await store.customInsert(
        '''INSERT INTO report_versions(node_id,status,content,parsed_json,profile_json,created,updated)
        VALUES(?,'complete','完整报告正文','{}','{}','synthetic','synthetic')''',
        variables: [Variable(node.id)],
      );
      await store.customStatement(
        "UPDATE report_nodes SET status='complete' WHERE id=?",
        [node.id],
      );
      await store.setReportStatus(id, 'complete');
      final cached = (await store.report(id))!;
      reports.partial = '报告控制器中的旧正文';
      final cleanup = GeneratedCleanup(store);
      final review = await CleanupReferenceScanner(
        cleanup,
      ).scan([await cleanup.inspect(fixture.book, 'report_version', version)]);
      await GeneratedCleanupCommitter(
        cleanup,
        available: () => true,
      ).commit(review);
      expect(reports.partial, isEmpty);
      expect(reports.notice, contains('清理'));
      expect(cached.status, 'complete');
      await expectLater(
        reports.validateReadingStructure(cached),
        throwsStateError,
      );
      expect((await store.usageTotals()).attempts, 0);

      // Removing a separate complete analysis body invalidates both output
      // displays; neither controller may automatically start a replacement.
      final output =
          (await store
                  .customSelect('SELECT id FROM analysis_outputs LIMIT 1')
                  .getSingle())
              .read<int>('id');
      analysis.partial = '解析控制器中的旧正文';
      reports.partial = '报告控制器中的旧正文';
      final second = await CleanupReferenceScanner(
        cleanup,
      ).scan([await cleanup.inspect(fixture.book, 'analysis_output', output)]);
      await GeneratedCleanupCommitter(
        cleanup,
        available: () => true,
      ).commit(second);
      expect(analysis.partial, isEmpty);
      expect(reports.partial, isEmpty);
      await expectLater(reports.material(output), throwsStateError);
      expect((await store.usageTotals()).attempts, 0);
    } finally {
      reports.dispose();
      analysis.dispose();
      await store.close();
    }
  });
}
