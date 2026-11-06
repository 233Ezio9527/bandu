import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:bandu_reader/ai/key_vault.dart';
import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/ai/work_coordinator.dart';
import 'package:bandu_reader/core/epub_presentation.dart';
import 'package:bandu_reader/core/epub_source.dart';
import 'package:bandu_reader/core/read_scope.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/core/text_filter_policy.dart';
import 'package:bandu_reader/data/cleanup_references.dart';
import 'package:bandu_reader/data/generated_cleanup.dart';
import 'package:bandu_reader/data/generated_cleanup_commit.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/reports/controller.dart';
import 'package:bandu_reader/reports/coverage.dart';
import 'package:bandu_reader/reports/export.dart';
import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

import 'helpers/report_access_fixture.dart';

class _NoKeys implements KeyVault {
  int reads = 0;
  @override
  Future<String?> read(String id) async {
    reads++;
    throw StateError('This local boundary test cannot read credentials');
  }

  @override
  Future<void> write(String id, String value) async =>
      throw UnimplementedError();
  @override
  Future<void> delete(String id) async => throw UnimplementedError();
}

class _RecordingStore extends ReaderStore {
  _RecordingStore() : super.forTest(NativeDatabase.memory());
  final selects = <String>[];
  void Function()? onChapterMetadata;
  @override
  Selectable<QueryRow> customSelect(
    String query, {
    List<Variable> variables = const [],
    Set<ResultSetImplementation> readsFrom = const {},
  }) {
    selects.add(query);
    if (query.contains('SELECT ordinal,title,start,end FROM chapters')) {
      onChapterMetadata?.call();
    }
    return super.customSelect(
      query,
      variables: variables,
      readsFrom: readsFrom,
    );
  }
}

Future<({int book, AiRepository ai})> _book(
  ReaderStore store,
  String text,
) async {
  final book = await store.addBook('独立边界样本', '/synthetic.txt');
  await store.addBlocks(book, [
    for (var a = 0; a < text.length; a += 2048)
      TextBlock(
        a ~/ 2048,
        a,
        text.substring(a, math.min(a + 2048, text.length)),
      ),
  ]);
  await store.setState(book, 'ready');
  final ai = AiRepository(store);
  await ai.saveProfile(
    const ApiProfile(
      id: 'p',
      name: '离线',
      baseUrl: 'https://synthetic.invalid',
      model: 'm',
      retries: 0,
    ),
  );
  await ai.saveSettings(book, const CompanionSettings(profileId: 'p'));
  return (book: book, ai: ai);
}

// Public preparation requires a contiguous full-book plan. Each independent
// plan has exactly one completed range; the valid prefix/suffix stay pending.
Future<int> _completeRange(
  ReaderStore store,
  int book,
  int units,
  int a,
  int z,
) async {
  final options = await store.analysisOptions(book);
  final ends = [if (a > 0) a, z, if (z < units) units];
  final job = await store.createAnalysisJob(
    bookId: book,
    mode: 'full',
    units: units,
    revision: options.revision,
    tokenLimit: 0,
    totalSegments: ends.length,
    focus: '',
    source: {},
    estimate: {},
  );
  var start = 0;
  final segments = <AnalysisSegmentDraft>[];
  for (final end in ends) {
    final source = await store.selection(book, start, end);
    segments.add(
      AnalysisSegmentDraft(
        segments.length,
        start,
        end,
        sha256.convert(utf8.encode(source.text)).toString(),
      ),
    );
    start = end;
  }
  await store.appendAnalysisSegments(job, segments);
  await store.finishAnalysisPreparation(job);
  final segment =
      (await store
              .customSelect(
                'SELECT id FROM analysis_segments WHERE job_id=? AND start=? AND end=?',
                variables: [Variable(job), Variable(a), Variable(z)],
              )
              .getSingle())
          .read<int>('id');
  final source = await store.selection(book, a, z);
  final output = await store.createAnalysisOutput(
    segment,
    sha256.convert(utf8.encode('synthetic-$job')).toString(),
    {
      'bookId': book,
      'start': a,
      'end': z,
      'text': source.text,
      'hidden': [
        for (final range in source.hidden) [range.start, range.end],
      ],
    },
    {},
    {},
  );
  await store.finishAnalysisOutput(
    output,
    '{"summary":"合成局部资料","facts":[]}',
    '合成局部资料',
    [],
  );
  return output;
}

ReportController _controller(
  AiRepository ai,
  _NoKeys vault, {
  ReportAllowedRanges? allowed,
  Future<bool> Function(SourceSelection, CompanionSettings)? canUse,
}) => ReportController(
  ai,
  vault,
  coordinator: AiWorkCoordinator(),
  canUse: canUse ?? (_, _) async => true,
  allowedRanges: allowed,
  requestFactory: () =>
      throw StateError('Local boundary checks cannot create an API transport'),
);

void main() {
  test('overlapping completed evidence is unioned once; a mixed image and literal spanning8192 are excluded without dropping other text', () async {
    final store = ReaderStore.forTest(NativeDatabase.memory()),
        vault = _NoKeys();
    final text = ('字' * 10000)
        .replaceRange(8191, 8194, '禁用词')
        .replaceRange(4000, 4001, '\uFFFC');
    final seed = await _book(store, text);
    await store.addChapters(seed.book, [
      ChapterEntry('本章', '', 0, text.length),
    ]);
    await store.addPresentation(seed.book, [
      const EpubRun(4000, 4001, EpubStyle(), image: 'images/local.png'),
    ]);
    await store.saveTextFilters(seed.book, [const TextFilterRule('禁用词')]);
    final controller = _controller(
      seed.ai,
      vault,
      allowed: (_, _) async => [SourceRange(0, text.length)],
    );
    try {
      final first = await _completeRange(
        store,
        seed.book,
        text.length,
        100,
        2100,
      );
      final second = await _completeRange(
        store,
        seed.book,
        text.length,
        1100,
        3100,
      );
      expect(first, isNot(second));
      expect((await controller.material(first)).source.start, 100);
      expect((await controller.material(second)).source.start, 1100);
      final page = await controller.coverage(seed.book);
      expect(page.eligibleUnits, 10000 - 1 - 3);
      expect(page.coveredUnits, 3000);
      expect(page.coveredUnits, lessThanOrEqualTo(page.eligibleUnits));
      expect(page.missingUnits, 6996);
      expect(page.items.single.missingUnits, 6996);
      expect(page.items.single.rangeCount, 4);
      expect(page.items.single.ranges, [
        const SourceRange(0, 100),
        const SourceRange(3100, 4000),
        const SourceRange(4001, 8191),
      ]);
      expect(await store.imageRanges(seed.book, 3999, 4002), [
        const SourceRange(4000, 4001),
      ]);
      expect((await store.selection(seed.book, 8190, 8195)).hidden, [
        const SourceRange(8191, 8194),
      ]);
      expect(vault.reads, 0);
      expect((await store.usageTotals()).attempts, 0);
    } finally {
      controller.dispose();
      await store.close();
    }
  });

  for (final mode in ['image', 'whitespace']) {
    test(
      '$mode-only permitted text needs no missing report analysis',
      () async {
        final store = ReaderStore.forTest(NativeDatabase.memory()),
            vault = _NoKeys();
        final text = mode == 'image' ? '\uFFFC' : ' \n\t\u3000';
        final seed = await _book(store, text);
        if (mode == 'image') {
          await store.addPresentation(seed.book, [
            const EpubRun(0, 1, EpubStyle(), image: 'local.png'),
          ]);
        }
        final controller = _controller(
          seed.ai,
          vault,
          allowed: (_, _) async => [SourceRange(0, text.length)],
        );
        try {
          final page = await controller.coverage(seed.book);
          expect(page.eligibleUnits, 0);
          expect(page.coveredUnits, 0);
          expect(page.missingUnits, 0);
          expect(page.items, isEmpty);
          expect(vault.reads, 0);
          expect((await store.usageTotals()).attempts, 0);
        } finally {
          controller.dispose();
          await store.close();
        }
      },
    );
  }

  test('strict scope snapshot clips rewound historical range and includes current visible text before stable read persistence', () async {
    final store = ReaderStore.forTest(NativeDatabase.memory()),
        vault = _NoKeys();
    final seed = await _book(store, '字' * 1000);
    await store.markRead(seed.book, [const SourceRange(0, 1000)]);
    final controller = _controller(
      seed.ai,
      vault,
      allowed: (_, settings) async {
        final read = await store.readRanges(seed.book, 0, 1000);
        return mergeRanges([
          const SourceRange(500, 600),
          for (final range in read)
            if (settings.historicalRead || range.start < 500)
              SourceRange(
                range.start,
                settings.historicalRead ? range.end : math.min(range.end, 500),
              ),
        ]);
      },
      canUse: (source, settings) => store.permitsSource(
        seed.book,
        SourceRange(source.start, source.end),
        visible: const [SourceRange(500, 600)],
        position: 500,
        historical: settings.historicalRead,
      ),
    );
    try {
      final rewound = await controller.coverage(seed.book);
      expect(rewound.eligibleUnits, 600);
      expect(rewound.missingUnits, 600);
      expect(rewound.items.single.ranges, [const SourceRange(0, 600)]);
      await store.customStatement('DELETE FROM read_ranges WHERE book_id=?', [
        seed.book,
      ]);
      final current = await controller.coverage(seed.book);
      expect(current.eligibleUnits, 100);
      expect(current.items.single.ranges, [const SourceRange(500, 600)]);
      expect(await store.readRanges(seed.book, 0, 1000), isEmpty);
      await store.markRead(seed.book, [const SourceRange(0, 1000)]);
      await seed.ai.saveSettings(
        seed.book,
        const CompanionSettings(profileId: 'p', historicalRead: true),
      );
      expect((await controller.coverage(seed.book)).eligibleUnits, 1000);
      expect(vault.reads, 0);
      expect((await store.usageTotals()).attempts, 0);
    } finally {
      controller.dispose();
      await store.close();
    }
  });

  test('strict coverage without a live scope snapshot fails explicitly instead of showing a false zero gap', () async {
    final store = ReaderStore.forTest(NativeDatabase.memory()),
        vault = _NoKeys();
    final seed = await _book(store, '字' * 1000);
    await store.markRead(seed.book, [const SourceRange(0, 1000)]);
    final controller = _controller(
      seed.ai,
      vault,
      canUse: (source, _) async => source.end <= 600,
    );
    try {
      await expectLater(controller.coverage(seed.book), throwsStateError);
      expect(vault.reads, 0);
      expect((await store.usageTotals()).attempts, 0);
    } finally {
      controller.dispose();
      await store.close();
    }
  });

  for (final kind in ['report_version', 'analysis_output']) {
    test(
      'actual late $kind cleanup invalidates frozen report export before any saver can receive it',
      () async {
        final store = ReaderStore.forTest(NativeDatabase.memory()),
            vault = _NoKeys();
        final seed = await seedReportAccessFixture(store, parts: 5);
        final controller = _controller(seed.repository, vault);
        final parent = await Directory('D:/codex-toolchains/temp/bandu')
            .create(recursive: true);
        final work = await parent.createTemp('report-late-marker-v058-');
        try {
          final id = await controller.prepare(seed.book);
          final nodes = await store
              .customSelect(
                'SELECT id FROM report_nodes WHERE report_id=? ORDER BY level,ordinal',
                variables: [Variable(id)],
              )
              .get();
          for (final node in nodes) {
            final body = jsonEncode({
              'brief': '合成已完成报告',
              'sections': [
                {
                  'heading': '依据',
                  'body': '只用于本地清理验证',
                  'refs': [1],
                  'inferred': true,
                },
              ],
            });
            await store.customStatement(
              "INSERT INTO report_versions(node_id,status,content,parsed_json,profile_json,created,updated) VALUES(?,'complete',?,?,'{}','synthetic','synthetic')",
              [node.read<int>('id'), body, body],
            );
            await store.customStatement(
              "UPDATE report_nodes SET status='complete' WHERE id=?",
              [node.read<int>('id')],
            );
          }
          await store.setReportStatus(id, 'complete');
          final report = (await store.report(id))!;
          final snapshot = await snapshotReport(
            controller,
            report,
            work,
            currentScopeOnly: true,
          );
          await validateReportSnapshot(
            controller,
            report,
            snapshot,
            currentScopeOnly: true,
            spoilersAcknowledged: false,
          );
          final records = await snapshot.readAsLines();
          final target = kind == 'report_version'
              ? jsonDecode(records[1])['version'] as int
              : (await store
                        .customSelect(
                          'SELECT id FROM analysis_outputs ORDER BY id LIMIT 1',
                        )
                        .getSingle())
                    .read<int>('id');
          final cleanup = GeneratedCleanup(store);
          final selection = await cleanup.inspect(seed.book, kind, target);
          final review = await CleanupReferenceScanner(cleanup)
              .scan([selection]);
          final receipt = await GeneratedCleanupCommitter(
            cleanup,
            available: () => true,
          ).commit(review);
          expect(receipt.keys, ['$kind:$target']);
          expect(
            (await store
                    .customSelect(
                      'SELECT kind,row_id FROM removed_generated WHERE kind=? AND row_id=?',
                      variables: [Variable(kind), Variable(target)],
                    )
                    .getSingle())
                .read<int>('row_id'),
            target,
          );
          expect((await store.report(id))!.status, 'stale');
          await expectLater(
            validateReportSnapshot(
              controller,
              report,
              snapshot,
              currentScopeOnly: true,
              spoilersAcknowledged: false,
            ),
            throwsStateError,
          );
          expect(
            await snapshot.readAsLines(),
            records,
            reason: 'Cleanup invalidates permission, not the frozen independent scratch bytes',
          );
          expect(vault.reads, 0);
          expect((await store.usageTotals()).attempts, 0);
        } finally {
          controller.dispose();
          await store.close();
        }
        // Small synthetic snapshots are retained; no cleanup operation is retried.
      },
    );
  }

  test('selected newest report version removed during scope await cannot pass export revalidation even while another complete version keeps the report valid', () async {
    final store = ReaderStore.forTest(NativeDatabase.memory());
    final vault = _NoKeys();
    final seed = await seedReportAccessFixture(store);
    final entered = Completer<void>(), release = Completer<void>();
    var gateArmed = false;
    final controller = _controller(
      seed.repository,
      vault,
      canUse: (_, _) async {
        if (gateArmed) {
          gateArmed = false;
          entered.complete();
          await release.future;
        }
        return true;
      },
    );
    final parent = await Directory('D:/codex-toolchains/temp/bandu')
        .create(recursive: true);
    final work = await parent.createTemp('report-version-await-v058-');
    try {
      final reportId = await controller.prepare(seed.book);
      final node =
          (await store
                  .customSelect(
                    'SELECT id FROM report_nodes WHERE report_id=?',
                    variables: [Variable(reportId)],
                  )
                  .getSingle())
              .read<int>('id');
      Future<int> complete(String text) {
        final body = jsonEncode({
          'brief': text,
          'sections': [
            {
              'heading': '合成依据',
              'body': text,
              'refs': [1],
              'inferred': true,
            },
          ],
        });
        return store.customInsert(
          "INSERT INTO report_versions(node_id,status,content,parsed_json,profile_json,created,updated) VALUES(?,'complete',?,?,'{}','synthetic','synthetic')",
          variables: [Variable(node), Variable(body), Variable(body)],
        );
      }

      final retained = await complete('保留的较早完整版本');
      final selected = await complete('快照采用但随后清理的最新版本');
      await store.customStatement(
        "UPDATE report_nodes SET status='complete' WHERE id=?",
        [node],
      );
      await store.setReportStatus(reportId, 'complete');
      final report = (await store.report(reportId))!;
      final snapshot = await snapshotReport(
        controller,
        report,
        work,
        currentScopeOnly: true,
      );
      final frozen = await snapshot.readAsString();
      final records = const LineSplitter().convert(frozen);
      expect(records, hasLength(2));
      expect(jsonDecode(records[1])['version'], selected);
      expect(frozen, contains('快照采用但随后清理的最新版本'));
      expect(frozen, isNot(contains('保留的较早完整版本')));

      // The real validator first checks this selected version, then reaches
      // material/scope validation. Removing it before the whole call starts
      // would miss the race: the alternate complete version prevents stale.
      gateArmed = true;
      final rejected = expectLater(
        validateReportSnapshot(
          controller,
          report,
          snapshot,
          currentScopeOnly: true,
          spoilersAcknowledged: false,
        ),
        throwsStateError,
      );
      await entered.future.timeout(const Duration(seconds: 5));
      final cleanup = GeneratedCleanup(store);
      final review = await CleanupReferenceScanner(cleanup)
          .scan([await cleanup.inspect(seed.book, 'report_version', selected)]);
      await GeneratedCleanupCommitter(
        cleanup,
        available: () => true,
      ).commit(review);
      expect(await store.generatedRemoved('report_version', selected), true);
      final remaining = await store.reportVersion(node, complete: true);
      expect(remaining!.id, retained);
      expect(remaining.content, contains('保留的较早完整版本'));
      expect((await store.report(reportId))!.status, 'complete');
      expect(
        (await store
                .customSelect(
                  'SELECT status FROM report_nodes WHERE id=?',
                  variables: [Variable(node)],
                )
                .getSingle())
            .read<String>('status'),
        'complete',
      );
      release.complete();
      await rejected;
      expect(await snapshot.readAsString(), frozen);
      expect(vault.reads, 0);
      expect((await store.usageTotals()).attempts, 0);
    } finally {
      if (!release.isCompleted) release.complete();
      controller.dispose();
      await store.close();
    }
    // Preserve only this small synthetic scratch snapshot as race evidence.
  });

  test('cancel during the first chapter metadata batch aborts before second batch, original-body read, key access or paid work', () async {
    final store = _RecordingStore(), vault = _NoKeys();
    final seed = await _book(store, '字' * 3010);
    await store.addChapters(seed.book, [
      for (var i = 0; i < 301; i++)
        ChapterEntry('合成章$i', '', i * 10, (i + 1) * 10),
    ]);
    var cancelled = false, batches = 0, progress = 0;
    final controller = _controller(
      seed.ai,
      vault,
      allowed: (_, _) async => [const SourceRange(0, 3010)],
    );
    store.selects.clear();
    store.onChapterMetadata = () {
      batches++;
      cancelled = true;
    };
    try {
      await expectLater(
        controller.coverage(
          seed.book,
          cancelled: () => cancelled,
          onProgress: (_) => progress++,
        ),
        throwsA(isA<ReportCoverageCancelled>()),
      );
      expect(
        batches,
        1,
        reason:
            'Cancellation must be checked inside metadata snapshot scanning',
      );
      expect(
        progress,
        0,
        reason: 'The source/body coverage phase must never begin',
      );
      expect(
        store.selects.where(
          (q) =>
              RegExp(
                r'\b(?:FROM|JOIN)\s+blocks\b',
                caseSensitive: false,
              ).hasMatch(q) &&
              q.contains('body'),
        ),
        isEmpty,
      );
      expect(vault.reads, 0);
      expect((await store.usageTotals()).attempts, 0);
      expect(await store.reports(seed.book), isEmpty);
      expect(await store.analysisJobs(seed.book), isEmpty);
    } finally {
      store.onChapterMetadata = null;
      controller.dispose();
      await store.close();
    }
  });
}
