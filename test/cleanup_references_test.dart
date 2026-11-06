import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/core/material_evidence.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/cleanup_references.dart';
import 'package:bandu_reader/data/generated_cleanup.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/ideas/attachment.dart';
import 'package:bandu_reader/ideas/repository.dart';
import 'package:bandu_reader/ideas/session.dart';
import 'package:bandu_reader/ideas/summary_context.dart';
import 'package:drift/drift.dart' show Variable;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart' as sqlite;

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
  const settings = CompanionSettings(profileId: 'offline', strict: false);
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
      await ai.saveSettings(id, settings);
    }
    origin = (await ai.create(
      await store.selection(book, 0, 4),
      profile,
      settings,
    )).update(content: '原来的完整解释', status: 'complete');
    await ai.save(origin);
  });
  tearDown(() => store.close());

  test('preview counts current notes, removed historical contexts, frozen cross-book snapshots and drafts without altering any of them', () async {
    final legacy = await notes.add(
      book,
      '将被修改的个人点子',
      [],
      explanationId: origin.id,
      excerpt: '旧摘录',
    );
    final attachment = IdeaAttachment.ai(
      origin,
      '保存的 AI 摘录',
      filterVersion: (await store.filterPolicy(book)).version,
    );
    final current = await notes.add(
      book,
      '当前个人点子',
      [],
      attachments: [attachment],
    );
    final second = await notes.add(other, '另一作品的个人点子', []);
    final session = IdeaSession(
      notes,
      ai,
      MemoryVault()..values['offline'] = 'synthetic-only',
      checkSource: (_, _) async {},
      scopeRevision: () => 0,
      available: () => true,
      requestFactory: () => ImmediateRequest((_) {}),
    );
    try {
      await session.summarizeAcrossBooks(other, [legacy.id, second.id]);
    } finally {
      session.dispose();
    }
    await notes.edit(
      legacy.id,
      title: '',
      body: '修改后仍保留的点子',
      tags: [],
      removeLegacyContext: true,
    );
    final draft = jsonEncode({
      'body': '没有保存的个人点子',
      'context': {
        'explanation': null,
        'excerpt': '',
        'attachments': [attachment.toJson()],
      },
    });
    await notes.saveDraft('new:$book:0', draft);
    await notes.saveDraft('reply:${current.id}', '想继续问的个人问题');
    final child = await ai.create(
      origin.source,
      profile,
      settings,
      parentId: origin.id,
    );
    await ai.save(
      child.update(
        content: '另一个已保存版本',
        status: 'complete',
        contextIds: [origin.id],
      ),
    );
    final snapshot = await cleanup.inspect(book, 'explanation', origin.id);
    final preview = await CleanupReferenceScanner(cleanup).scan([snapshot]);
    expect(preview.references['ideas'], 1);
    expect(preview.references['ideaRevisions'], 1);
    expect(preview.references['ideaSnapshots'], 1);
    expect(preview.references['drafts'], 2);
    expect(preview.references['aiHistory'], 1);
    expect(
      preview.retainedUserBytes,
      greaterThan(utf8.encode(current.body).length),
    );
    expect(preview.payloadBytes, utf8.encode(origin.content).length);
    expect(preview.signature, matches(RegExp(r'^[0-9a-f]{64}$')));
    await preview.requireCurrent(cleanup);
    expect(() => preview.references.clear(), throwsUnsupportedError);
    expect(
      (await notes.byId(current.id))!.attachments.single.key,
      attachment.key,
    );
    expect((await notes.revisions(legacy.id)), hasLength(1));
    expect(await notes.draft('new:$book:0'), draft);
    expect((await ai.byId(origin.id))!.content, origin.content);
    await notes.saveDraft('reply:${current.id}', '后来改动了草稿');
    await expectLater(preview.requireCurrent(cleanup), throwsStateError);
  });

  test('material, reuse and report dependencies use typed identities rather than coincident numeric ids', () async {
    final fixture = await seedReportAccessFixture(store, parts: 2);
    final rows = await store
        .customSelect(
          'SELECT o.id,s.start,s.end FROM analysis_outputs o JOIN analysis_segments s ON s.id=o.segment_id ORDER BY o.id',
        )
        .get();
    final output = rows.first.read<int>('id');
    await store.customStatement(
      'UPDATE analysis_outputs SET reused_from=? WHERE id=?',
      [output, rows.last.read<int>('id')],
    );
    final source = await store.selection(
      fixture.book,
      rows.first.read<int>('start'),
      rows.first.read<int>('end'),
    );
    final material = MaterialEvidence.checked(output, source, '银狐等候旅人', []);
    final related = await ai.create(fixture.source, profile, settings);
    await ai.save(
      related.update(
        content: '使用资料的旧解释',
        status: 'complete',
        recallSources: [source],
        materials: [material],
      ),
    );
    final report = await store.customInsert(
      "INSERT INTO reports(book_id,revision,dependency,settings_json,focus,status,created,updated) VALUES(?,0,'fixture','{}','','preparing','now','now')",
      variables: [Variable(fixture.book)],
    );
    final leaf = await store.appendReportNode(report, 0, 0, outputs: [output]);
    await store.appendReportNode(report, 1, 0, children: [leaf]);
    final version = await store.customInsert(
      "INSERT INTO report_versions(node_id,status,content,parsed_json,profile_json,created,updated) VALUES(?,'paused','partial','{}','{}','now','now')",
      variables: [Variable(leaf)],
    );
    final scanner = CleanupReferenceScanner(cleanup);
    final analysis = await scanner.scan([
      await cleanup.inspect(fixture.book, 'analysis_output', output),
    ]);
    expect(analysis.references['aiHistory'], 1);
    expect(analysis.references['analysisReuses'], 1);
    expect(analysis.references['reportInputs'], 1);
    expect(analysis.references['ideas'], 0);
    final reportPreview = await scanner.scan([
      await cleanup.inspect(fixture.book, 'report_version', version),
    ]);
    expect(reportPreview.references['reportAncestors'], 1);
    expect(reportPreview.references['aiHistory'], 0);
    expect((await ai.byId(origin.id))!.content, origin.content);
  });

  test('cancellation leaves all data intact and invalid selections cannot be reviewed', () async {
    await notes.add(
      book,
      '保留的想法',
      [],
      explanationId: origin.id,
      excerpt: '保存的上下文',
    );
    final snapshot = await cleanup.inspect(book, 'explanation', origin.id);
    final scanner = CleanupReferenceScanner(cleanup);
    var cancelled = false;
    await expectLater(
      scanner.scan(
        [snapshot],
        cancelled: () => cancelled,
        onProgress: (_, _) => cancelled = true,
      ),
      throwsStateError,
    );
    await cleanup.requireUnchanged(snapshot);
    expect((await ai.byId(origin.id))!.content, origin.content);
    await expectLater(scanner.scan([]), throwsArgumentError);
    await expectLater(scanner.scan([snapshot, snapshot]), throwsArgumentError);
    await expectLater(
      scanner.scan([
        await GeneratedCleanup(store).inspect(book, 'explanation', origin.id),
      ]),
      throwsStateError,
    );
  });

  test('oversized or deeply nested reference metadata cannot be skipped to authorize cleanup', () async {
    await notes.saveDraft(
      'new:$book:0',
      'x' * (CleanupReferenceScanner.metadataBytes + 1),
    );
    var snapshot = await cleanup.inspect(book, 'explanation', origin.id);
    await expectLater(
      CleanupReferenceScanner(cleanup).scan([snapshot]),
      throwsStateError,
    );
    await notes.saveDraft('new:$book:0', '${'[' * 40}0${']' * 40}');
    snapshot = await cleanup.inspect(book, 'explanation', origin.id);
    await expectLater(
      CleanupReferenceScanner(cleanup).scan([snapshot]),
      throwsStateError,
    );
    expect((await ai.byId(origin.id))!.content, origin.content);
  });

  test('summary follow-up drafts and manual edits are counted as retained user data', () async {
    final point = await notes.add(book, '保留的个人点子', []);
    final snapshot = jsonEncode({
      'ids': [point.id],
      'notes': [point.snapshot()],
      'context': [],
    });
    final run = await notes.createRun(
      bookId: book,
      kind: 'summary',
      question: '',
      snapshot: snapshot,
      settings: jsonEncode(settings.toJson()),
      model: 'synthetic',
    );
    await notes.output(run.id, '完整总结正文', 'complete', '', null);
    final edit = await store.saveSummaryEdit(run.id, '用户自己的整理稿');
    await store.saveSummaryDraft(run.id, '尚未保存的整理稿');
    final reply = SummaryReplyDraft(
      '准备追问的问题',
      parentId: run.id,
      editId: edit.id,
    ).encode();
    await notes.saveDraft('summary:$book', reply);
    final child = await notes.createRun(
      bookId: book,
      parentId: run.id,
      kind: 'summary',
      question: '继续讨论',
      snapshot: jsonEncode({
        'ids': [point.id],
        'notes': [point.snapshot()],
        'context': [run.id],
        'summaryEdit': {
          'id': edit.id,
          'run': run.id,
          'body': edit.body,
          'created': edit.created,
        },
      }),
      settings: jsonEncode(settings.toJson()),
      model: 'synthetic',
    );
    await notes.output(child.id, '另一个已保存回答', 'complete', '', null);
    final preview = await CleanupReferenceScanner(cleanup)
        .scan([await cleanup.inspect(book, 'idea_run', run.id)]);
    expect(preview.references['ideaSnapshots'], 1);
    expect(preview.references['drafts'], 2);
    expect(preview.references['summaryEdits'], 1);
    expect(
      preview.retainedUserBytes,
      greaterThan(utf8.encode(edit.body).length),
    );
    expect((await store.summaryEdit(edit.id))!.body, edit.body);
    expect(await store.summaryDraft(run.id), '尚未保存的整理稿');
    expect(await notes.draft('summary:$book'), reply);
    expect((await notes.run(run.id))!.content, '完整总结正文');
  });

  test('an external writer during reference scan invalidates review without deleting either record', () async {
    final root = await Directory.systemTemp.createTemp(
      'bandu-reference-revision-',
    );
    final file = File('${root.path}/reader.sqlite');
    final disk = ReaderStore(file);
    try {
      final id = await disk.addBook('磁盘书', '/synthetic.txt');
      await disk.addBlocks(id, [const TextBlock(0, 0, '保留原文')]);
      final repository = AiRepository(disk), points = IdeaRepository(disk);
      final answer = await repository.create(
        await disk.selection(id, 0, 4),
        profile,
        settings,
      );
      await repository.save(
        answer.update(content: '保留的回答', status: 'complete'),
      );
      await points.add(
        id,
        '扫描前的个人点子',
        [],
        explanationId: answer.id,
        excerpt: '保存的摘录',
      );
      final service = GeneratedCleanup(disk);
      final snapshot = await service.inspect(id, 'explanation', answer.id);
      var inserted = false;
      await expectLater(
        CleanupReferenceScanner(service).scan(
          [snapshot],
          onProgress: (section, _) {
            if (section == 'ideas' && !inserted) {
              final writer = sqlite.sqlite3.open(file.path);
              try {
                writer.execute(
                  'INSERT INTO ideas(book_id,body,tags,created,explanation_id,excerpt) VALUES(?,?,?,?,?,?)',
                  [id, '外部新写入的个人点子', '[]', 'now', answer.id, '外部保存的摘录'],
                );
                inserted = true;
              } finally {
                writer.close();
              }
            }
          },
        ),
        throwsStateError,
      );
      expect(inserted, true);
      expect((await repository.byId(answer.id))!.content, '保留的回答');
      expect(
        (await disk.customSelect('SELECT count(*) n FROM ideas').getSingle())
            .read<int>('n'),
        2,
      );
      final fresh = await CleanupReferenceScanner(service)
          .scan([await service.inspect(id, 'explanation', answer.id)]);
      expect(fresh.references['ideas'], 2);
    } finally {
      await disk.close();
      if (root.parent.absolute.path != Directory.systemTemp.absolute.path ||
          !root.path.contains('bandu-reference-revision-')) {
        throw StateError('Unexpected fixture');
      }
      await root.delete(recursive: true);
    }
  });
}
