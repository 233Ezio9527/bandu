import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/ai/chat_client.dart';
import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/ai/task_routes.dart';
import 'package:bandu_reader/ai/work_coordinator.dart';
import 'package:bandu_reader/analysis/controller.dart';
import 'package:bandu_reader/core/epub_source.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/core/text_filter_policy.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/reports/controller.dart';
import 'package:bandu_reader/reports/structured_report.dart';
import 'package:bandu_reader/reports/export.dart';
import 'package:bandu_reader/reports/snapshot_writer.dart';
import 'package:bandu_reader/reports/pdf_export.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

import 'ai_repository_test.dart' show MemoryVault;

class _Mock extends ChatRequest {
  _Mock(this.reply);
  final String Function(ApiProfile, List<Map<String, String>>) reply;
  @override
  Stream<ChatEvent> stream(
    ApiProfile p,
    String key,
    List<Map<String, String>> m, {
    Uri? testEndpoint,
  }) async* {
    yield ChatEvent(text: reply(p, m), usage: 23, finish: 'stop');
  }
}

void main() {
  late ReaderStore store;
  late AiRepository repository;
  late AnalysisController analysis;
  late ReportController reports;
  late AiWorkCoordinator coordinator;
  late int book, limit;
  var invalid = false;
  final sent = <String>[];
  const settings = CompanionSettings(
    profileId: 'p',
    taskRoutes: {AiTask.deepReport: AiTaskRoute(model: 'report-model')},
  );
  setUp(() async {
    store = ReaderStore.forTest(NativeDatabase.memory());
    repository = AiRepository(store);
    book = await store.addBook('银狐原创样本', '/mock.txt');
    final parts = [for (var i = 0; i < 5; i++) '第$i段银狐在桥边等待。', '未来隐藏的结局。'];
    final text = parts.join();
    limit = parts.take(5).join().length;
    await store.addBlocks(book, [TextBlock(0, 0, text)]);
    var start = 0;
    await store.addChapters(book, [
      for (var i = 0; i < parts.length; i++)
        ChapterEntry('第$i章', '', start, (start += parts[i].length)),
    ]);
    await store.setState(book, 'ready');
    await repository.saveProfile(
      const ApiProfile(
        id: 'p',
        name: '离线',
        baseUrl: 'https://example.invalid',
        model: 'analysis-model',
        isDefault: true,
        retries: 0,
      ),
    );
    await repository.saveSettings(book, settings);
    final vault = MemoryVault()..values['p'] = 'offline-only';
    coordinator = AiWorkCoordinator();
    ChatRequest factory() => _Mock((p, m) {
      if (p.model == 'analysis-model') {
        return jsonEncode({'summary': '本段有一件事。', 'facts': []});
      }
      sent.add(jsonEncode(m));
      return invalid
          ? '不合规输出'
          : jsonEncode({
              'brief': '银狐的等待可能有原因，资料不足。',
              'sections': [
                {
                  'heading': '人物动机',
                  'body': '银狐的等待原因尚不明确，需要继续核对原文。',
                  'refs': [1],
                  'inferred': true,
                },
              ],
            });
    });
    analysis = AnalysisController(
      repository,
      vault,
      coordinator: coordinator,
      requestFactory: factory,
    );
    reports = ReportController(
      repository,
      vault,
      coordinator: coordinator,
      requestFactory: factory,
      canUse: (source, _) async => source.bookId == book && source.end <= limit,
    );
    await analysis.start(
      await analysis.prepare(await analysis.estimate(book), mode: 'full'),
    );
    sent.clear();
    invalid = false;
  });
  tearDown(() async {
    reports.pause(immediately: true);
    await reports.waitForIdle();
    reports.dispose();
    analysis.pause(immediately: true);
    await analysis.waitForIdle();
    analysis.dispose();
    await store.close();
  });

  test('report task prompt is captured by preparation and a changed prompt requires manual reprepare', () async {
    await repository.saveSettings(
      book,
      settings.copyWith(
        taskPrompts: {AiTask.deepReport: '报告提示标记', AiTask.analysis: '不属于报告的标记'},
      ),
    );
    final id = await reports.prepare(book);
    await repository.saveSettings(
      book,
      settings.copyWith(taskPrompts: {AiTask.deepReport: '新的报告提示标记'}),
    );
    await reports.start(id);
    expect(sent, isEmpty);
    expect(reports.notice, contains('提示词已变化'));
    expect((await store.reportProgress(id)).complete, 0);
    final fresh = await reports.prepare(book);
    await reports.start(fresh);
    expect(sent, isNotEmpty);
    expect(sent.every((m) => m.contains('新的报告提示标记')), true);
    expect(sent.join(), isNot(contains('不属于报告的标记')));
    expect(sent.join(), isNot(contains('未来隐藏')));
    expect((await store.report(id))!.settings.toString(), contains('报告提示标记'));
  });
  test('offline preparation excludes unread material; four-way hierarchy and source closure survive completion', () async {
    final id = await reports.prepare(book);
    expect(sent, isEmpty);
    expect((await store.reportProgress(id)).materials, 5);
    expect((await store.reportProgress(id)).nodes, 3);
    await reports.start(id);
    expect((await store.report(id))!.status, 'complete');
    expect(sent, hasLength(3));
    expect(sent.join(), isNot(contains('未来隐藏')));
    expect(sent.last, contains('下层报告'));
    expect(sent.last, contains('资料边界'));
    expect(
      (await store.usageTotals(filter: AiUsageFilter(reportId: id))).attempts,
      3,
    );
    await store.recoverReports();
    await reports.start(id);
    expect(sent, hasLength(3));
    limit = 0;
    await expectLater(
      reports.validate((await store.report(id))!),
      throwsStateError,
    );
  });
  test('run cap, restart and failed retry preserve immutable partial versions and completed children', () async {
    final id = await reports.prepare(book, tokenLimit: 1);
    await reports.start(id);
    expect(sent, hasLength(1));
    expect((await store.reportProgress(id)).complete, 1);
    expect((await store.report(id))!.status, 'paused');
    await store.customStatement('UPDATE reports SET token_limit=0 WHERE id=?', [
      id,
    ]);
    invalid = true;
    await reports.start(id);
    expect(sent, hasLength(2));
    final failed = await store
        .customSelect(
          "SELECT id,content FROM report_versions WHERE content='不合规输出'",
        )
        .getSingle();
    invalid = false;
    await reports.start(id);
    expect(sent, hasLength(4));
    expect((await store.report(id))!.status, 'complete');
    expect(
      (await store
              .customSelect(
                'SELECT content FROM report_versions WHERE id=${failed.read<int>('id')}',
              )
              .getSingle())
          .read<String>('content'),
      '不合规输出',
    );
    expect(
      (await store.usageTotals(filter: AiUsageFilter(reportId: id))).attempts,
      4,
    );
  });
  test('queued immediate pause performs no transport or usage and requires manual resume', () async {
    final id = await reports.prepare(book), lease = await coordinator.acquire();
    final running = reports.start(id);
    for (var i = 0; i < 300 && coordinator.waitingBackground == 0; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(coordinator.waitingBackground, 1);
    reports.pause(immediately: true);
    lease.release();
    await running;
    expect(sent, isEmpty);
    expect(
      (await store.usageTotals(filter: AiUsageFilter(reportId: id))).attempts,
      0,
    );
    expect((await store.report(id))!.status, 'paused');
    await reports.start(id);
    expect(sent, hasLength(3));
  });
  test('filter edits invalidate reports without reparsing and strict mode hides older non-strict report', () async {
    await repository.saveSettings(
      book,
      const CompanionSettings(
        profileId: 'p',
        strict: false,
        taskRoutes: {AiTask.deepReport: AiTaskRoute(model: 'report-model')},
      ),
    );
    final id = await reports.prepare(book);
    expect((await store.reportProgress(id)).materials, 6);
    await reports.start(id);
    expect((await store.report(id))!.status, 'complete');
    await repository.saveSettings(book, settings);
    await expectLater(
      reports.validate((await store.report(id))!),
      throwsStateError,
    );
    final calls = sent.length;
    await store.saveTextFilters(book, [const TextFilterRule('银狐')]);
    expect((await store.report(id))!.status, 'stale');
    await reports.start(id);
    expect(sent, hasLength(calls));
  });
  test('explicit report reading acknowledgement permits existing output only and never bypasses stale source checks', () async {
    final id = await reports.prepare(book);
    await reports.start(id);
    final report = (await store.report(id))!;
    final calls = sent.length;
    limit = 0;
    await expectLater(
      reports.validate(report),
      throwsA(isA<ReportSpoilerRestriction>()),
    );
    await reports.validateForReading(report, spoilersAcknowledged: true);
    await expectLater(
      reports.validate(report),
      throwsA(isA<ReportSpoilerRestriction>()),
    );
    await expectLater(
      reports.validateForReading(report, spoilersAcknowledged: false),
      throwsA(isA<ReportSpoilerRestriction>()),
    );
    final work = await Directory.systemTemp.createTemp('bandu-report-ack-');
    try {
      await expectLater(
        snapshotReport(reports, report, Directory('${work.path}/blocked')),
        throwsA(isA<ReportSpoilerRestriction>()),
      );
      final snapshot = await snapshotReport(
        reports,
        report,
        Directory('${work.path}/allowed'),
        spoilersAcknowledged: true,
      );
      expect(
        jsonDecode((await snapshot.readAsLines()).first)['spoilers'],
        true,
      );
      expect((await repository.settings(book)).strict, true);
      expect(
        await store.readRanges(book, 0, (await store.books()).single.units),
        isEmpty,
      );
      expect(sent.length, calls);
      await store.saveTextFilters(book, [const TextFilterRule('银狐')]);
      await expectLater(
        reports.validateForReading(
          (await store.report(id))!,
          spoilersAcknowledged: true,
        ),
        throwsStateError,
      );
      await expectLater(
        snapshotReport(
          reports,
          (await store.report(id))!,
          Directory('${work.path}/stale'),
          spoilersAcknowledged: true,
        ),
        throwsStateError,
      );
    } finally {
      await work.delete(recursive: true);
    }
  });

  test('report node reading follows all descendant sources and rejects wrong report nodes', () async {
    final id = await reports.prepare(book);
    await reports.start(id);
    final report = (await store.report(id))!;
    final nodes = await store
        .customSelect(
          'SELECT id,level,ordinal FROM report_nodes WHERE report_id=$id ORDER BY level,ordinal',
        )
        .get();
    limit = '第0段银狐在桥边等待。第1段银狐在桥边等待。第2段银狐在桥边等待。第3段银狐在桥边等待。'.length;
    final first = nodes.first.read<int>('id'),
        later = nodes[1].read<int>('id'),
        root = nodes.last.read<int>('id');
    await reports.validateForReading(
      report,
      nodeId: first,
      spoilersAcknowledged: false,
    );
    final ids = nodes.map((r) => r.read<int>('id')).toList();
    expect(
      await reports.readableNodes(report, ids, spoilersAcknowledged: false),
      {first},
    );
    expect(
      await reports.readableNodes(report, ids, spoilersAcknowledged: true),
      ids.toSet(),
    );
    await expectLater(
      reports.readableNodes(
        report,
        List.filled(21, first),
        spoilersAcknowledged: true,
      ),
      throwsArgumentError,
    );
    for (final node in [later, root]) {
      await expectLater(
        reports.validateForReading(
          report,
          nodeId: node,
          spoilersAcknowledged: false,
        ),
        throwsA(isA<ReportSpoilerRestriction>()),
      );
    }
    await expectLater(
      reports.validateForReading(
        report,
        nodeId: -1,
        spoilersAcknowledged: true,
      ),
      throwsStateError,
    );
    expect(sent.length, 3);
  });

  test('empty allowed range fails preparation without orphaning an unhandled future or paid task', () async {
    limit = 0;
    await expectLater(reports.prepare(book), throwsStateError);
    await reports.waitForIdle();
    expect(sent, isEmpty);
  });
  test('scoped snapshot exports all completed sections as Markdown and embedded Chinese PDF', () async {
    final id = await reports.prepare(book);
    await reports.start(id);
    final report = (await store.report(id))!;
    final work = await Directory.systemTemp.createTemp(
      'bandu-report-export-test-',
    );
    try {
      final snapshot = await snapshotReport(
        reports,
        report,
        work,
        details: true,
      );
      final records = await snapshot.readAsLines();
      expect(records, hasLength(4));
      final md = await ReportExportJob().run(
        snapshot,
        File('${work.path}/report.md'),
        pdf: false,
      );
      final text = await md.readAsString();
      expect(text, contains('深度拆书报告'));
      expect(text, contains('银狐原创样本'));
      expect(text, contains('人物动机'));
      expect(text, contains('普通导出重新导入后是独立报告'));
      expect(text, isNot(contains('未来隐藏')));
      final font = await File('assets/fonts/BanduReportSC-Regular.ttf')
          .readAsBytes();
      final pdf = await writeReportSnapshot(
        snapshot,
        File('${work.path}/report.pdf'),
        pdf: true,
        font: font,
      );
      final pdfHandle = await pdf.open();
      try {
        expect(await pdfHandle.read(5), '%PDF-'.codeUnits);
      } finally {
        await pdfHandle.close();
      }
      expect(await pdf.length(), greaterThan(10000));
      final target = File('${work.path}/missing-glyph.pdf');
      await expectLater(
        writeReportPdf(
          target,
          font,
          const ReportPdfMetadata('测试', '原创书'),
          const [ReportPdfSection('测试', '暂不支持的表情🤓')],
        ),
        throwsFormatException,
      );
      expect(await target.exists(), false);
      await target.writeAsString('existing-file');
      await expectLater(
        writeReportPdf(
          target,
          font,
          const ReportPdfMetadata('测试', '原创书'),
          const [ReportPdfSection('测试', '正常文字')],
        ),
        throwsA(isA<FileSystemException>()),
      );
      expect(await target.readAsString(), 'existing-file');
      final cancelled = ReportExportJob();
      final pending = cancelled.run(
        snapshot,
        File('${work.path}/cancelled.md'),
        pdf: false,
      );
      cancelled.cancel();
      await expectLater(pending, throwsStateError);
      expect(await File('${work.path}/cancelled.md').exists(), false);
      limit = 0;
      await expectLater(
        snapshotReport(reports, report, Directory('${work.path}/blocked')),
        throwsStateError,
      );
      expect(
        (await store.usageTotals(filter: AiUsageFilter(reportId: id))).attempts,
        3,
      );
    } finally {
      await work.delete(recursive: true);
    }
  });

  test('structured report rejects fabricated references and oversized nested fields', () {
    final good = {
      'brief': '材料不足',
      'sections': [
        {
          'heading': '分析',
          'body': '仍需验证',
          'refs': [1],
          'inferred': true,
        },
      ],
    };
    expect(
      StructuredReport.parse(jsonEncode(good), 1).sections.single.inferred,
      true,
    );
    for (final refs in [
      [2],
      [0],
      [],
      [1, 1],
    ]) {
      expect(
        () => StructuredReport.parse(
          jsonEncode({
            ...good,
            'sections': [
              {'heading': '分析', 'body': '仍需验证', 'refs': refs, 'inferred': true},
            ],
          }),
          1,
        ),
        throwsFormatException,
      );
    }
    expect(
      () => StructuredReport.parse('${'[' * 17}0${']' * 17}', 1),
      throwsFormatException,
    );
  });
}
