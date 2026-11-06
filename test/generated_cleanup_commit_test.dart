import 'dart:convert';

import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/core/read_scope.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/cleanup_references.dart';
import 'package:bandu_reader/data/generated_cleanup.dart';
import 'package:bandu_reader/data/generated_cleanup_commit.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/ideas/attachment_access.dart';
import 'package:bandu_reader/ideas/repository.dart';
import 'package:bandu_reader/ideas/session.dart';
import 'package:drift/drift.dart' show Variable;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

import 'ai_repository_test.dart' show MemoryVault;
import 'conversation_test.dart' show ImmediateRequest;
import 'helpers/report_access_fixture.dart';

void main() {
  late ReaderStore store;
  late AiRepository ai;
  late IdeaRepository notes;
  late GeneratedCleanup cleanup;
  late int book, other;
  late AiExplanation origin;
  const profile = ApiProfile(
    id: 'offline',
    name: '离线',
    baseUrl: 'https://example.invalid',
    model: 'synthetic',
    isDefault: true,
  );
  const settings = CompanionSettings(profileId: 'offline');
  setUp(() async {
    store = ReaderStore.forTest(NativeDatabase.memory());
    ai = AiRepository(store);
    notes = IdeaRepository(store);
    cleanup = GeneratedCleanup(store);
    await ai.saveProfile(profile);
    book = await store.addBook('甲书', '/synthetic-a.txt');
    other = await store.addBook('乙书', '/synthetic-b.txt');
    for (final id in [book, other]) {
      await store.addBlocks(id, [const TextBlock(0, 0, '银狐守桥。')]);
      await store.setState(id, 'ready');
      await store.markRead(id, [const SourceRange(0, 5)]);
      await store.saveReadingState(id, const ReadingState(offset: 5));
      await ai.saveSettings(id, settings);
    }
    origin = (await ai.create(
      await store.selection(book, 0, 4),
      profile,
      settings,
    )).update(content: '完整解释一', status: 'complete');
    await ai.save(origin);
  });
  tearDown(() => store.close());

  Future<GeneratedCleanupPreview> preview(
    int owner,
    List<(String, int)> ids,
  ) async {
    final selected = <GeneratedCleanupSnapshot>[];
    for (final id in ids) {
      selected.add(await cleanup.inspect(owner, id.$1, id.$2));
    }
    return CleanupReferenceScanner(cleanup).scan(selected);
  }

  Future<
    ({
      int book,
      int report,
      int leaf,
      int sibling,
      int parent,
      int root,
      Map<int, int> versions,
    })
  >
  reportTree() async {
    final fixture = await seedReportAccessFixture(store, parts: 2);
    final outputs = await store
        .customSelect(
          'SELECT o.id FROM analysis_outputs o JOIN analysis_segments s ON s.id=o.segment_id JOIN analysis_jobs j ON j.id=s.job_id WHERE j.book_id=? ORDER BY o.id',
          variables: [Variable(fixture.book)],
        )
        .get();
    final report = await store.customInsert(
      "INSERT INTO reports(book_id,revision,dependency,settings_json,focus,status,created,updated) VALUES(?,0,'fixture','{}','','preparing','now','now')",
      variables: [Variable(fixture.book)],
    );
    final leaf = await store.appendReportNode(
      report,
      0,
      0,
      outputs: [outputs[0].read<int>('id')],
    );
    final sibling = await store.appendReportNode(
      report,
      0,
      1,
      outputs: [outputs[1].read<int>('id')],
    );
    final parent = await store.appendReportNode(
      report,
      1,
      0,
      children: [leaf, sibling],
    );
    final root = await store.appendReportNode(report, 2, 0, children: [parent]);
    final versions = <int, int>{};
    for (final node in [leaf, sibling, parent, root]) {
      versions[node] = await store.customInsert(
        "INSERT INTO report_versions(node_id,status,content,parsed_json,profile_json,created,updated) VALUES(?,'complete',?,?,'{}','now','now')",
        variables: [
          Variable(node),
          Variable('节点 $node 原报告正文'),
          Variable(jsonEncode({'brief': '节点 $node 原解析正文'})),
        ],
      );
      await store.customStatement(
        "UPDATE report_nodes SET status='complete' WHERE id=?",
        [node],
      );
    }
    await store.setReportStatus(report, 'complete');
    return (
      book: fixture.book,
      report: report,
      leaf: leaf,
      sibling: sibling,
      parent: parent,
      root: root,
      versions: versions,
    );
  }

  Future<String> nodeStatus(int id) async =>
      (await store
              .customSelect(
                'SELECT status FROM report_nodes WHERE id=?',
                variables: [Variable(id)],
              )
              .getSingle())
          .read<String>('status');

  test('commit clears only reviewed bodies while retaining user excerpts, edits, sources and historical usage', () async {
    final note = await notes.add(
      book,
      '自己的想法可保留',
      [],
      explanationId: origin.id,
      excerpt: '解释一',
    );
    final run = await notes.createRun(
      bookId: book,
      kind: 'summary',
      question: '',
      snapshot: jsonEncode({
        'ids': [note.id],
        'notes': [note.snapshot()],
      }),
      settings: jsonEncode(settings.toJson()),
      model: 'synthetic',
    );
    await notes.output(run.id, '完整总结一', 'complete', '', null);
    final edit = await store.saveSummaryEdit(run.id, '自己的整理稿');
    await store.saveSummaryDraft(run.id, '自己的草稿');
    final kept = (await ai.create(
      await store.selection(other, 0, 4),
      profile,
      settings,
    )).update(content: '另一书的解释保留', status: 'complete');
    await ai.save(kept);
    final usage = await store.beginUsageAttempt(
      bookId: book,
      callId: 'synthetic-history-only',
      attempt: 1,
      task: 'explain',
      profileId: profile.id,
      profileName: profile.name,
      model: profile.model,
      inputBytes: 12,
      messageCount: 2,
      outputLimit: 100,
    );
    await store.updateUsageAttempt(
      usage,
      outputBytes: 12,
      reportedTotal: 10,
      state: 'complete',
    );
    final review = await preview(book, [
      ('explanation', origin.id),
      ('idea_run', run.id),
    ]);
    final receipt = await GeneratedCleanupCommitter(
      cleanup,
      available: () => true,
    ).commit(review);
    expect(receipt.keys.toSet(), {
      'explanation:${origin.id}',
      'idea_run:${run.id}',
    });
    expect(receipt.payloadBytes, review.payloadBytes);
    expect((await ai.byId(origin.id))!.content, isEmpty);
    expect((await notes.run(run.id))!.content, isEmpty);
    expect((await ai.byId(kept.id))!.content, kept.content);
    expect((await notes.byId(note.id))!.body, note.body);
    expect((await notes.byId(note.id))!.excerpt, '解释一');
    expect((await store.summaryEdit(edit.id))!.body, edit.body);
    expect(await store.summaryDraft(run.id), '自己的草稿');
    expect((await store.selection(book, 0, 5)).text, '银狐守桥。');
    expect((await store.usageTotals()).attempts, 1);
    expect((await store.usageTotals()).reportedTokens, 10);
    await expectLater(ai.save(origin), throwsA(isA<Exception>()));
    await expectLater(
      GeneratedCleanupCommitter(cleanup, available: () => true).commit(review),
      throwsStateError,
    );
    // Explicitly saved excerpts remain usable under real strict source checks.
    var requests = 0;
    final session = IdeaSession(
      notes,
      ai,
      MemoryVault()..values[profile.id] = 'synthetic-only',
      checkSource: (source, policy) =>
          checkDetachedIdeaSource(store, source, policy),
      scopeRevision: () => 0,
      available: () => true,
      requestFactory: () => ImmediateRequest((_) => requests++),
    );
    try {
      await session.discuss((await notes.byId(note.id))!);
      expect(session.current!.status, 'complete');
      expect(requests, 1);
    } finally {
      session.dispose();
    }
  });

  test('cancellation after one processed item rolls back payloads, markers, facts, FTS and job state together', () async {
    final fixture = await seedReportAccessFixture(store);
    final row = await store
        .customSelect('SELECT id,segment_id,content FROM analysis_outputs')
        .getSingle();
    final output = row.read<int>('id');
    await store.customStatement(
      'INSERT INTO analysis_facts VALUES(?,?,?,?,?,?,?)',
      [output, 0, '人物', '银狐', '在桥边等候旅人', '银狐', 0],
    );
    await store.removeAnalysisOutputIndex(output);
    await store.ensureAnalysisIndex(fixture.book);
    final cached =
        (await store
                .customSelect(
                  'SELECT tokens FROM analysis_search WHERE output_id=?',
                  variables: [Variable(output)],
                )
                .getSingle())
            .read<String>('tokens');
    final token = cached.split(' ').first;
    Future<int> hits() async =>
        (await store
                .customSelect(
                  'SELECT count(*) n FROM analysis_fts WHERE analysis_fts MATCH ?',
                  variables: [Variable(token)],
                )
                .getSingle())
            .read<int>('n');
    final beforeHits = await hits();
    final answer = (await ai.create(
      fixture.source,
      profile,
      settings,
    )).update(content: '另一个完整结果', status: 'complete');
    await ai.save(answer);
    final review = await preview(fixture.book, [
      ('analysis_output', output),
      ('explanation', answer.id),
    ]);
    var cancelled = false;
    await expectLater(
      GeneratedCleanupCommitter(cleanup, available: () => true).commit(
        review,
        cancelled: () => cancelled,
        onProgress: (done, _) => cancelled = done == 1,
      ),
      throwsStateError,
    );
    expect(
      (await store
              .customSelect(
                'SELECT content FROM analysis_outputs WHERE id=?',
                variables: [Variable(output)],
              )
              .getSingle())
          .read<String>('content'),
      row.read<String>('content'),
    );
    expect((await ai.byId(answer.id))!.content, answer.content);
    expect(
      (await store
              .customSelect('SELECT count(*) n FROM removed_generated')
              .getSingle())
          .read<int>('n'),
      0,
    );
    expect(
      (await store
              .customSelect(
                'SELECT count(*) n FROM analysis_facts WHERE output_id=?',
                variables: [Variable(output)],
              )
              .getSingle())
          .read<int>('n'),
      1,
    );
    expect(await hits(), beforeHits);
    expect(
      (await store
              .customSelect(
                'SELECT tokens FROM analysis_search WHERE output_id=?',
                variables: [Variable(output)],
              )
              .getSingle())
          .read<String>('tokens'),
      cached,
    );
    expect(
      (await store
              .customSelect(
                'SELECT status FROM analysis_segments WHERE id=?',
                variables: [Variable(row.read<int>('segment_id'))],
              )
              .getSingle())
          .read<String>('status'),
      'complete',
    );
  });

  test('analysis cleanup removes only its derived cache and makes dependent work explicitly stale without starting AI', () async {
    final fixture = await seedReportAccessFixture(store);
    final row = await store
        .customSelect('SELECT id,segment_id FROM analysis_outputs')
        .getSingle();
    final output = row.read<int>('id');
    await store.customStatement(
      'INSERT INTO analysis_facts VALUES(?,?,?,?,?,?,?)',
      [output, 0, '人物', '银狐', '在桥边等候旅人', '银狐', 0],
    );
    final report = await store.customInsert(
      "INSERT INTO reports(book_id,revision,dependency,settings_json,focus,status,created,updated) VALUES(?,0,'fixture','{}','','preparing','now','now')",
      variables: [Variable(fixture.book)],
    );
    final node = await store.appendReportNode(report, 0, 0, outputs: [output]);
    final version = await store.customInsert(
      "INSERT INTO report_versions(node_id,status,content,parsed_json,profile_json,created,updated) VALUES(?,'complete','旧报告正文','{}','{}','now','now')",
      variables: [Variable(node)],
    );
    await store.customStatement(
      "UPDATE reports SET status='complete' WHERE id=?",
      [report],
    );
    final review = await preview(fixture.book, [('analysis_output', output)]);
    await GeneratedCleanupCommitter(
      cleanup,
      available: () => true,
    ).commit(review);
    expect(await store.generatedRemoved('analysis_output', output), true);
    expect(
      await store
          .customSelect(
            'SELECT 1 FROM analysis_facts WHERE output_id=?',
            variables: [Variable(output)],
          )
          .get(),
      isEmpty,
    );
    expect(
      await store
          .customSelect(
            'SELECT 1 FROM analysis_search WHERE output_id=?',
            variables: [Variable(output)],
          )
          .get(),
      isEmpty,
    );
    await store.ensureAnalysisIndex(fixture.book);
    expect(
      await store
          .customSelect(
            'SELECT 1 FROM analysis_search WHERE output_id=?',
            variables: [Variable(output)],
          )
          .get(),
      isEmpty,
    );
    await expectLater(
      store.customStatement('INSERT INTO analysis_search VALUES(?,?,?)', [
        output,
        fixture.book,
        'late',
      ]),
      throwsA(isA<Exception>()),
    );
    expect((await store.report(report))!.status, 'stale');
    expect(
      (await store
              .customSelect(
                'SELECT content FROM report_versions WHERE id=?',
                variables: [Variable(version)],
              )
              .getSingle())
          .read<String>('content'),
      '旧报告正文',
    );
    expect(
      (await store
              .customSelect('SELECT count(*) n FROM analysis_jobs')
              .getSingle())
          .read<int>('n'),
      1,
    );
    expect(
      (await store.customSelect('SELECT status FROM analysis_jobs').getSingle())
          .read<String>('status'),
      'stale',
    );
    expect((await store.usageTotals()).attempts, 0);
  });

  test('clearing the last complete report leaf invalidates all ancestors while preserving their bodies and the independent sibling', () async {
    final tree = await reportTree();
    final version = tree.versions[tree.leaf]!;
    final review = await preview(tree.book, [('report_version', version)]);
    expect(review.references['reportAncestors'], 2);
    await GeneratedCleanupCommitter(
      cleanup,
      available: () => true,
    ).commit(review);

    final cleared = (await store.reportVersion(tree.leaf))!;
    expect(cleared.id, version);
    expect(cleared.status, 'paused');
    expect(cleared.content, isEmpty);
    expect(cleared.parsed, isEmpty);
    expect(await store.generatedRemoved('report_version', version), true);
    for (final node in [tree.leaf, tree.parent, tree.root]) {
      expect(await nodeStatus(node), 'failed');
    }
    expect(await nodeStatus(tree.sibling), 'complete');
    final report = (await store.report(tree.report))!;
    expect(report.status, 'stale');
    expect(report.error, contains('手动'));
    for (final node in [tree.sibling, tree.parent, tree.root]) {
      final kept = (await store.reportVersion(node))!;
      expect(kept.id, tree.versions[node]);
      expect(kept.status, 'complete');
      expect(kept.content, '节点 $node 原报告正文');
      expect(kept.parsed['brief'], '节点 $node 原解析正文');
      expect(await store.generatedRemoved('report_version', kept.id), false);
    }
    await expectLater(
      store.customStatement(
        "UPDATE report_versions SET content='迟到正文',parsed_json='{\"brief\":\"迟到正文\"}',status='complete' WHERE id=?",
        [version],
      ),
      throwsA(isA<Exception>()),
    );
    expect(await store.customSelect('PRAGMA foreign_key_check').get(), isEmpty);
    expect((await store.usageTotals()).attempts, 0);
  });

  for (final status in ['paused', 'failed', 'complete']) {
    test(
      'clearing an old $status report version preserves the other complete version and the report tree',
      () async {
        final tree = await reportTree();
        final old = tree.versions[tree.leaf]!;
        await store.customStatement(
          'UPDATE report_versions SET status=? WHERE id=?',
          [status, old],
        );
        final current = await store.customInsert(
          "INSERT INTO report_versions(node_id,status,content,parsed_json,profile_json,created,updated) VALUES(?,'complete','仍在使用的新正文','{\"brief\":\"当前报告\"}','{}','later','later')",
          variables: [Variable(tree.leaf)],
        );
        final review = await preview(tree.book, [('report_version', old)]);
        await GeneratedCleanupCommitter(
          cleanup,
          available: () => true,
        ).commit(review);
        expect(await store.generatedRemoved('report_version', old), true);
        final cleared = await store
            .customSelect(
              'SELECT content,parsed_json,status FROM report_versions WHERE id=?',
              variables: [Variable(old)],
            )
            .getSingle();
        expect(cleared.read<String>('content'), isEmpty);
        expect(cleared.read<String>('parsed_json'), '{}');
        expect(cleared.read<String>('status'), 'paused');
        final kept = (await store.reportVersion(tree.leaf, complete: true))!;
        expect(kept.id, current);
        expect(kept.content, '仍在使用的新正文');
        expect(kept.parsed['brief'], '当前报告');
        expect(await store.generatedRemoved('report_version', current), false);
        expect((await store.report(tree.report))!.status, 'complete');
        for (final node in [tree.leaf, tree.sibling, tree.parent, tree.root]) {
          expect(await nodeStatus(node), 'complete');
        }
        for (final node in [tree.sibling, tree.parent, tree.root]) {
          expect((await store.reportVersion(node))!.content, '节点 $node 原报告正文');
        }
        expect((await store.usageTotals()).attempts, 0);
      },
    );
  }

  for (final invalid in ['stale', 'busy', 'unavailable', 'wrong-service']) {
    test('$invalid review cannot mutate any generated body', () async {
      final review = await preview(book, [('explanation', origin.id)]);
      var service = cleanup;
      if (invalid == 'stale') {
        await notes.add(
          book,
          '预览后的新个人点子',
          [],
          explanationId: origin.id,
          excerpt: '解释一',
        );
      } else if (invalid == 'busy') {
        await ai.create(
          await store.selection(other, 0, 4),
          profile,
          settings,
          status: 'queued',
        );
      } else if (invalid == 'wrong-service') {
        service = GeneratedCleanup(store);
      }
      await expectLater(
        GeneratedCleanupCommitter(
          service,
          available: () => invalid != 'unavailable',
        ).commit(review),
        throwsStateError,
      );
      expect((await ai.byId(origin.id))!.content, origin.content);
      expect(await store.generatedRemoved('explanation', origin.id), false);
    });
  }
}
