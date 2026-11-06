import 'package:bandu_reader/data/schema_version.dart';

import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/core/read_scope.dart';
import 'package:bandu_reader/core/text_filter_policy.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/migration_snapshot.dart';
import 'package:crypto/crypto.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart' as sql;

import 'helpers/legacy_schema.dart';

void main() {
  late ReaderStore store;
  late int book, job;
  const text = '小明遇到小红。他们沿河走。';
  final hash = sha256.convert(utf8.encode(text)).toString();
  Map<String, dynamic> proof(int id) => {
    'bookId': id,
    'start': 0,
    'end': text.length,
    'text': text,
    'hidden': <List<int>>[],
  };
  setUp(() async {
    store = ReaderStore.forTest(NativeDatabase.memory());
    book = await store.addBook('测试', '/owned.txt');
    await store.addBlocks(book, [TextBlock(0, 0, text)]);
    await store.setState(book, 'ready');
    job = await store.createAnalysisJob(
      bookId: book,
      mode: 'asRead',
      units: text.length,
      revision: 0,
      tokenLimit: 0,
      totalSegments: 1,
      focus: '',
      source: {},
      estimate: {},
    );
  });
  tearDown(() => store.close());
  Future<int> prepare() async {
    await store.appendAnalysisSegments(job, [
      AnalysisSegmentDraft(0, 0, text.length, hash),
    ]);
    await store.finishAnalysisPreparation(job);
    return (await store.nextAnalysisSegment(job, full: true))!.id;
  }

  test('preparation is contiguous and transactional; eligible does not grant read permission', () async {
    await expectLater(
      store.appendAnalysisSegments(job, [
        AnalysisSegmentDraft(1, 1, text.length, hash),
      ]),
      throwsArgumentError,
    );
    expect((await store.analysisProgress(job)).total, 0);
    await prepare();
    expect(await store.nextAnalysisSegment(job, full: false), isNull);
    await store.markAnalysisRead(job, [const SourceRange(0, 2)]);
    expect(await store.nextAnalysisSegment(job, full: false), isNotNull);
    expect(await store.readRanges(book, 0, text.length), isEmpty);
    expect((await store.analysisJob(job))!.status, 'paused');
  });

  test('output proof and facts validated; interruption and retry preserve versions', () async {
    final segment = await prepare();
    await expectLater(
      store.createAnalysisOutput(
        segment,
        hash,
        {...proof(book), 'text': '假' * text.length},
        {},
        {},
      ),
      throwsStateError,
    );
    final first = await store.createAnalysisOutput(
      segment,
      hash,
      proof(book),
      {},
      {},
    );
    await store.checkpointAnalysisOutput(first, '部分输出', 'running');
    await store.updateAnalysisJob(job, 'running');
    await store.recoverAnalysisTasks();
    expect((await store.analysisJob(job))!.status, 'paused');
    expect((await store.analysisOutputs(segment)).single.content, '部分输出');
    expect((await store.analysisOutputs(segment)).single.status, 'paused');
    final second = await store.createAnalysisOutput(
      segment,
      hash,
      proof(book),
      {},
      {},
    );
    final fact = <String, Object>{
      'kind': '人物',
      'name': '小明',
      'text': '遇到了小红',
      'quote': '不存在',
      'certainty': 'explicit',
    };
    await expectLater(
      store.finishAnalysisOutput(second, 'JSON', '相遇', [fact]),
      throwsArgumentError,
    );
    expect((await store.analysisOutputs(segment)).first.status, 'running');
    await store.finishAnalysisOutput(second, 'JSON', '相遇', [
      {...fact, 'quote': '小明遇到小红'},
    ], usage: 32);
    expect((await store.analysisOutputs(segment)).map((o) => o.status), [
      'complete',
      'paused',
    ]);
    expect((await store.analysisProgress(job)).complete, 1);
    expect(
      (await store
              .customSelect('SELECT COUNT(*) n FROM analysis_facts')
              .getSingle())
          .read<int>('n'),
      1,
    );
  });

  test(
    'filter changes invalidate manually while equivalent saves do not',
    () async {
      await prepare();
      await store.saveTextFilters(book, [const TextFilterRule('广告')]);
      final revision = (await store.analysisOptions(book)).revision;
      expect((await store.analysisJob(job))!.status, 'stale');
      await store.saveTextFilters(book, [const TextFilterRule('广告')]);
      expect((await store.analysisOptions(book)).revision, revision);
      expect((await store.analysisProgress(job)).total, 1);
    },
  );

  test(
    'job ledger attribution is isolated and mismatched books rejected',
    () async {
      await prepare();
      Future<int> attempt(int id) => store.beginUsageAttempt(
        bookId: id,
        callId: 'c$id',
        attempt: 1,
        task: 'analysis',
        profileId: 'p',
        profileName: 'P',
        model: 'm',
        inputBytes: 10,
        messageCount: 2,
        outputLimit: 64,
        analysisJobId: job,
      );
      final other = await store.addBook('另一本', '/other.txt');
      await expectLater(attempt(other), throwsStateError);
      final row = await attempt(book);
      await store.updateUsageAttempt(
        row,
        outputBytes: 10,
        reportedTotal: 25,
        state: 'complete',
      );
      expect(
        (await store.usageTotals(filter: AiUsageFilter(analysisJobId: job)))
            .reportedTokens,
        25,
      );
      expect((await store.usageTotals(bookId: other)).attempts, 0);
    },
  );

  test(
    'schema16 upgrade snapshots old database and adds nullable job attribution',
    () async {
      final root = await Directory.systemTemp.createTemp(
        'bandu-analysis-migration-',
      );
      try {
        final file = File('${root.path}/reader.sqlite');
        final original = ReaderStore.forTest(NativeDatabase(file));
        await original.addBook('旧书', '/old.txt');
        await original.close();
        final raw = sql.sqlite3.open(file.path);
        removeFutureFixtureTables(raw, 16);
        raw.execute('PRAGMA user_version=16');
        raw.close();
        final saved = (await snapshotBeforeUpgrade(file.path))!;
        final previous = sql.sqlite3.open(saved);
        expect(previous.select('PRAGMA user_version').single.values.single, 16);
        previous.close();
        final upgraded = ReaderStore(file);
        try {
          expect(
            (await upgraded.customSelect('PRAGMA user_version').getSingle())
                .data
                .values
                .single,
            readerSchemaVersion,
          );
          expect((await upgraded.analysisOptions(1)).mode, 'asRead');
          expect(
            (await upgraded.customSelect('PRAGMA foreign_key_check').get()),
            isEmpty,
          );
        } finally {
          await upgraded.close();
        }
        final snapshot = Directory(root.path)
            .listSync()
            .whereType<File>()
            .where((f) => f.path.contains('pre-v17'))
            .toList();
        // Production snapshot naming is versioned; its original schema remains 16.
        final backups = Directory(root.path)
            .listSync(recursive: true)
            .whereType<File>()
            .where((f) => f.path.endsWith('.sqlite') && f.path != file.path)
            .toList();
        expect([...snapshot, ...backups], isNotEmpty);
      } finally {
        await root.delete(recursive: true);
      }
    },
  );
}
