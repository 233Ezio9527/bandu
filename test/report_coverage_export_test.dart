import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/ai/key_vault.dart';
import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/pricing.dart';
import 'package:bandu_reader/ai/task_routes.dart';
import 'package:bandu_reader/ai/work_coordinator.dart';
import 'package:bandu_reader/core/epub_source.dart';
import 'package:bandu_reader/core/read_scope.dart';
import 'package:bandu_reader/core/text_filter_policy.dart';
import 'package:bandu_reader/core/source_fingerprint.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/source_cleanup.dart';
import 'package:bandu_reader/data/source_versions.dart';
import 'package:bandu_reader/reports/controller.dart';
import 'package:bandu_reader/reports/export.dart';
import 'package:bandu_reader/reports/snapshot_writer.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:crypto/crypto.dart';

import 'helpers/report_access_fixture.dart';

class NoReportKeys implements KeyVault {
  int reads = 0;
  @override
  Future<String?> read(String id) async {
    reads++;
    throw StateError('Local checks must not read a key');
  }

  @override
  Future<void> write(String id, String value) async =>
      throw UnimplementedError();
  @override
  Future<void> delete(String id) async => throw UnimplementedError();
}

void main() {
  test('removed old canonical source stays unavailable to local gap inspection without borrowing its new version', () async {
    final store = ReaderStore.forTest(NativeDatabase.memory()),
        vault = NoReportKeys();
    final seed = await seedReportAccessFixture(store);
    final parent = await Directory('D:/codex-toolchains/temp/bandu')
        .create(recursive: true);
    final root = await parent.createTemp('report-removed-source-v058-');
    final originals = await Directory('${root.path}/originals').create();
    final controller = ReportController(
      seed.repository,
      vault,
      coordinator: AiWorkCoordinator(),
      canUse: (_, _) async => true,
      allowedRanges: (_, _) async => [SourceRange(0, seed.source.end)],
      requestFactory: () => throw StateError('No automatic task'),
    );
    try {
      final old = await File('${originals.path}/old.txt')
          .writeAsString(seed.source.text);
      await store.customStatement('UPDATE books SET path=? WHERE id=?', [
        old.path,
        seed.book,
      ]);
      await store.saveOriginalFingerprint(
        seed.book,
        'old.txt',
        'txt',
        SourceFingerprint(
          sha256.convert(utf8.encode(seed.source.text)).toString(),
          await old.length(),
        ),
      );
      const nextText = '新版保留原文。';
      final file = await File('${originals.path}/new.txt')
              .writeAsString(nextText),
          next = await store.addBook('新版', file.path);
      await store.addBlocks(next, [const TextBlock(0, 0, nextText)]);
      await store.setState(next, 'ready');
      await store.saveOriginalFingerprint(
        next,
        'new.txt',
        'txt',
        SourceFingerprint(
          sha256.convert(utf8.encode(nextText)).toString(),
          await file.length(),
        ),
      );
      final versions = SourceVersions(store, originals);
      await versions.publish(await versions.prepare(seed.book), next);
      final cleanup = SourceCleanup(store, root);
      await cleanup.commit(await cleanup.inspect(seed.book));
      expect(await store.sourceRemoved(seed.book), true);
      await expectLater(
        controller.coverage(seed.book),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('旧原文版本已手动清理'),
          ),
        ),
      );
      expect(await file.readAsString(), nextText);
      expect(vault.reads, 0);
      expect((await store.usageTotals()).attempts, 0);
    } finally {
      controller.dispose();
      await store.close();
    }
  });
  test('missing coverage uses completed canonical evidence, not descriptors, and excludes unread titles/stale/filter-only content', () async {
    final store = ReaderStore.forTest(NativeDatabase.memory()),
        vault = NoReportKeys();
    final seed = await seedReportAccessFixture(
      store,
      parts: 3,
      chapterTitles: ['已读甲', '已读乙', '未读结局标题'],
    );
    final part = seed.source.end ~/ 3, end = part * 2;
    final controller = ReportController(
      seed.repository,
      vault,
      coordinator: AiWorkCoordinator(),
      canUse: (s, _) async => s.end <= end,
      allowedRanges: (_, _) async => [SourceRange(0, end)],
      requestFactory: () =>
          throw StateError('No automatic report/analysis request'),
    );
    try {
      await store.customStatement(
        "UPDATE analysis_outputs SET status='failed' WHERE id=2",
      );
      final page = await controller.coverage(seed.book);
      expect(page.eligibleUnits, end);
      expect(page.coveredUnits, part);
      expect(page.missingChapters, 1);
      expect(page.outsideScopeChapters, 1);
      expect(page.items.single.title, '已读乙');
      expect(page.items.single.ranges, [SourceRange(part, end)]);
      expect(page.items.map((r) => r.title), isNot(contains('未读结局标题')));
      await store.invalidateAnalysis(seed.book);
      final stale = await controller.coverage(seed.book);
      expect(stale.coveredUnits, 0);
      expect(stale.missingChapters, 2);
      await store.saveTextFilters(seed.book, [
        const TextFilterRule('银狐在桥边等待旅人。'),
      ]);
      final filtered = await controller.coverage(seed.book);
      expect(filtered.eligibleUnits, 0);
      expect(filtered.missingUnits, 0);
      expect(filtered.items, isEmpty);
      expect(vault.reads, 0);
      expect((await store.usageTotals()).attempts, 0);
    } finally {
      controller.dispose();
      await store.close();
    }
  });

  test('zero-output local gap list is paged20 with exact total; cancelled scans and comics create no task or usage', () async {
    final store = ReaderStore.forTest(NativeDatabase.memory()),
        vault = NoReportKeys();
    final seed = await seedReportAccessFixture(store, parts: 45),
        part = seed.source.end ~/ 45;
    final controller = ReportController(
      seed.repository,
      vault,
      coordinator: AiWorkCoordinator(),
      canUse: (_, _) async => true,
      allowedRanges: (_, _) async => [SourceRange(0, seed.source.end)],
      requestFactory: () => throw StateError('No AI'),
    );
    try {
      await store.addChapters(seed.book, [
        for (var i = 0; i < 45; i++)
          ChapterEntry('章节$i', '', i * part, (i + 1) * part),
      ]);
      await store.customStatement(
        "UPDATE analysis_outputs SET status='paused'",
      );
      final page = await controller.coverage(seed.book, page: 1);
      expect(page.missingChapters, 45);
      expect(page.items, hasLength(20));
      expect(page.items.first.ordinal, 20);
      expect(page.hasNext, true);
      final last = await controller.coverage(seed.book, page: 2);
      expect(last.items, hasLength(5));
      expect(last.hasNext, false);
      var stop = false;
      await expectLater(
        controller.coverage(
          seed.book,
          cancelled: () => stop,
          onProgress: (_) => stop = true,
        ),
        throwsA(isA<Exception>()),
      );
      await expectLater(controller.prepare(seed.book), throwsStateError);
      expect(controller.notice, isNot(contains('已请求 AI')));
      expect((await store.reports(seed.book)).single.status, 'failed');
      await store.setShelfMetadata(seed.book, contentType: 'comic');
      await expectLater(controller.coverage(seed.book), throwsStateError);
      expect(vault.reads, 0);
      expect((await store.usageTotals()).attempts, 0);
    } finally {
      controller.dispose();
      await store.close();
    }
  });

  test('current-safe export omits hidden descendants and ancestor summaries, full branch requires acknowledgement; revalidation catches scope tightening', () async {
    final store = ReaderStore.forTest(NativeDatabase.memory()),
        vault = NoReportKeys();
    final seed = await seedReportAccessFixture(store, parts: 5);
    var limit = seed.source.end;
    final controller = ReportController(
      seed.repository,
      vault,
      coordinator: AiWorkCoordinator(),
      canUse: (s, _) async => s.end <= limit,
      requestFactory: () => throw StateError('No AI'),
    );
    final root = await Directory('D:/codex-toolchains/temp/bandu')
        .create(recursive: true);
    final work = await root.createTemp('report-current-scope-v058-');
    try {
      final id = await controller.prepare(seed.book);
      final rows = await store
          .customSelect(
            'SELECT * FROM report_nodes WHERE report_id=$id ORDER BY level,ordinal',
          )
          .get();
      for (final row in rows) {
        final text = row.read<int>('level') > 0
            ? 'ROOT HIDDEN SUMMARY'
            : row.read<int>('ordinal') == 0
            ? 'SAFE SECTION'
            : 'LATE HIDDEN SECTION';
        final parsed = jsonEncode({
          'brief': text,
          'sections': [
            {
              'heading': '依据',
              'body': text,
              'refs': [1],
              'inferred': true,
            },
          ],
        });
        await store.customStatement(
          "INSERT INTO report_versions(node_id,status,content,parsed_json,profile_json,created,updated) VALUES(?,'complete',?,?,'{}','','')",
          [row.read<int>('id'), parsed, parsed],
        );
        await store.customStatement(
          "UPDATE report_nodes SET status='complete' WHERE id=?",
          [row.read<int>('id')],
        );
      }
      await store.setReportStatus(id, 'complete');
      final report = (await store.report(id))!;
      limit = seed.source.end * 4 ~/ 5;
      final snapshot = await snapshotReport(
        controller,
        report,
        Directory('${work.path}/current'),
        currentScopeOnly: true,
      );
      final lines = await snapshot.readAsLines(),
          meta = jsonDecode(lines.first) as Map;
      expect(meta['scopeMode'], 'currentAllowed');
      expect(meta['spoilers'], false);
      expect(lines, hasLength(2));
      expect(lines.join(), contains('SAFE SECTION'));
      expect(lines.join(), isNot(contains('ROOT HIDDEN SUMMARY')));
      expect(lines.join(), isNot(contains('LATE HIDDEN SECTION')));
      expect(meta['coverage'], contains('$limit / ${seed.source.end}'));
      final md = await writeReportSnapshot(
        snapshot,
        File('${work.path}/safe.md'),
        pdf: false,
      );
      expect(await md.readAsString(), contains('安全分节'));
      expect(await md.readAsString(), isNot(contains('ROOT HIDDEN')));
      final pdf = await writeReportSnapshot(
        snapshot,
        File('${work.path}/safe.pdf'),
        pdf: true,
        font: await File('assets/fonts/BanduReportSC-Regular.ttf')
            .readAsBytes(),
      );
      final handle = await pdf.open();
      try {
        expect(await handle.read(5), '%PDF-'.codeUnits);
      } finally {
        await handle.close();
      }
      await expectLater(
        snapshotReport(
          controller,
          report,
          Directory('${work.path}/unacknowledged'),
        ),
        throwsA(isA<ReportSpoilerRestriction>()),
      );
      final full = await snapshotReport(
        controller,
        report,
        Directory('${work.path}/full'),
        spoilersAcknowledged: true,
      );
      expect(await full.readAsString(), contains('ROOT HIDDEN SUMMARY'));
      expect(jsonDecode((await full.readAsLines()).first)['spoilers'], true);
      limit = 0;
      await expectLater(
        validateReportSnapshot(
          controller,
          report,
          snapshot,
          currentScopeOnly: true,
          spoilersAcknowledged: false,
        ),
        throwsA(isA<ReportSpoilerRestriction>()),
      );
      await validateReportSnapshot(
        controller,
        report,
        full,
        currentScopeOnly: false,
        spoilersAcknowledged: true,
      );
      expect(vault.reads, 0);
      expect((await store.usageTotals()).attempts, 0);
    } finally {
      controller.dispose();
      await store.close();
    }
    // Retain the small owned synthetic snapshots for independent inspection.
  });

  test('offline report estimate counts every level and repeated task prompt, range for future children, output ceilings and optional exact-model pricing', () async {
    final store = ReaderStore.forTest(NativeDatabase.memory()),
        vault = NoReportKeys();
    final seed = await seedReportAccessFixture(store, parts: 5);
    final controller = ReportController(
      seed.repository,
      vault,
      coordinator: AiWorkCoordinator(),
      canUse: (_, _) async => true,
      requestFactory: () =>
          throw StateError('Estimate must not create transport'),
    );
    try {
      final id = await controller.prepare(seed.book),
          before = await controller.estimate(id);
      expect(before.requests, 3);
      expect(before.unknownChildren, 2);
      expect(before.output.high, 3 * 2048);
      expect(before.input.high, greaterThan(2 * 96000));
      expect(before.approximateCost, isNull);
      await seed.repository.saveSettings(
        seed.book,
        CompanionSettings(
          profileId: 'p',
          taskPrompts: {AiTask.deepReport: '偏好' * 1000},
        ),
      );
      await expectLater(controller.estimate(id), throwsStateError);
      final next = await controller.prepare(seed.book),
          after = await controller.estimate(next);
      expect(after.input.low - before.input.low, greaterThan(1500));
      expect(after.input.high - before.input.high, greaterThan(12000));
      expect(after.toJson()['exactTokenizer'], false);
      expect(after.toJson()['scope'], contains('every level'));
      final profile = (await seed.repository.profiles()).single;
      await seed.repository.saveProfile(
        ApiProfile.fromJson({
          ...profile.toJson(),
          'maxTokens': 8192,
          'pricing': const ApiPricing(
            model: 'm',
            currency: 'CNY',
            inputMicroPerMillion: 1000000,
            outputMicroPerMillion: 2000000,
          ).toJson(),
        }),
      );
      final priced = await controller.estimate(next);
      expect(priced.outputLimit, 4096);
      expect(priced.approximateCost!.display, contains('CNY'));
      expect(priced.approximateCost!.highMicro, greaterThan(BigInt.zero));
      final node =
          (await store
                  .customSelect(
                    'SELECT id FROM report_nodes WHERE report_id=$next AND level=0 ORDER BY ordinal LIMIT 1',
                  )
                  .getSingle())
              .read<int>('id');
      final parsed = jsonEncode({
        'brief': '已有完成分节',
        'sections': [
          {
            'heading': '依据',
            'body': '这份已完成分节作为实际汇总输入',
            'refs': [1],
            'inferred': true,
          },
        ],
      });
      await store.customStatement(
        "INSERT INTO report_versions(node_id,status,content,parsed_json,profile_json,created,updated) VALUES(?,'complete',?,?,'{}','','')",
        [node, parsed, parsed],
      );
      await store.customStatement(
        "UPDATE report_nodes SET status='complete' WHERE id=?",
        [node],
      );
      final remaining = await controller.estimate(next);
      expect(remaining.requests, 2);
      expect(remaining.complete, 1);
      expect(remaining.unknownChildren, 1);
      expect(remaining.output.high, 2 * 4096);
      expect(remaining.input.high, lessThan(priced.input.high));
      expect(vault.reads, 0);
      expect((await store.usageTotals()).attempts, 0);
    } finally {
      controller.dispose();
      await store.close();
    }
  });
}
