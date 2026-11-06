import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/ai/session.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/core/text_filter_policy.dart';
import 'package:bandu_reader/data/cleanup_references.dart';
import 'package:bandu_reader/data/generated_cleanup.dart';
import 'package:bandu_reader/data/generated_cleanup_commit.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/ideas/repository.dart';
import 'package:bandu_reader/ideas/backup_validation.dart';
import 'package:bandu_reader/ideas/history_access.dart';
import 'package:bandu_reader/ideas/reader_edit_origin.dart';
import 'package:bandu_reader/ideas/session.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart' as sqlite;

import 'ai_repository_test.dart' show MemoryVault;
import 'conversation_test.dart' show DelayedVault, ImmediateRequest, until;

void main() {
  late ReaderStore store;
  late AiRepository ai;
  late IdeaRepository notes;
  late GeneratedCleanup cleanup;
  late int book;
  late AiExplanation explanation;
  late Idea note;
  late MemoryVault vault;
  const settings = CompanionSettings(profileId: 'offline', strict: false);
  const profile = ApiProfile(
    id: 'offline',
    name: '离线测试',
    baseUrl: 'https://example.invalid',
    model: 'synthetic',
    isDefault: true,
  );
  setUp(() async {
    store = ReaderStore.forTest(NativeDatabase.memory());
    ai = AiRepository(store);
    notes = IdeaRepository(store);
    cleanup = GeneratedCleanup(store);
    book = await store.addBook('人工测试小说', '/synthetic.txt');
    await store.addBlocks(book, [const TextBlock(0, 0, '银狐守桥，旅人还在等待。')]);
    await ai.saveProfile(profile);
    await ai.saveSettings(book, settings);
    explanation = (await ai.create(
      await store.selection(book, 0, 5),
      profile,
      settings,
    )).update(content: '将清理的完整解释', status: 'complete');
    await ai.save(explanation);
    note = await notes.add(book, '我认为银狐正在观察旅人', []);
    vault = MemoryVault()..values[profile.id] = 'synthetic-key';
  });
  tearDown(() => store.close());

  Future<void> clear(String kind, int id) async {
    final selection = await cleanup.inspect(book, kind, id);
    final preview = await CleanupReferenceScanner(cleanup).scan([selection]);
    await GeneratedCleanupCommitter(
      cleanup,
      available: () => true,
    ).commit(preview);
  }

  // Simulates another owner clearing an already-loaded dependency while an
  // asynchronous vault lookup is pending. No real library or request is used.
  Future<void> clearDuringLookup(String kind, int id) async {
    final table = kind == 'explanation' ? 'ai_explanations' : 'idea_runs';
    await store.transaction(() async {
      await store.customStatement(
        "UPDATE $table SET content='',status='paused' WHERE id=?",
        [id],
      );
      await store.customStatement(
        'INSERT INTO removed_generated(kind,row_id,book_id,preview_sha256,payload_bytes,removed) VALUES(?,?,?,?,?,?)',
        [kind, id, book, List.filled(64, 'a').join(), 20, '2026-10-23'],
      );
    });
  }

  Future<IdeaRun> makeRun({bool summary = false}) async {
    final run = await notes.createRun(
      bookId: book,
      ideaId: summary ? null : note.id,
      kind: summary ? 'summary' : 'discussion',
      question: '合成测试问题',
      snapshot: jsonEncode({
        'filterVersion': (await store.filterPolicy(book)).version,
        'ids': [note.id],
        'notes': [note.snapshot()],
      }),
      settings: jsonEncode(settings.toJson()),
      model: profile.model,
    );
    await notes.output(run.id, '将清理的完整灵感回答', 'complete', '', null);
    return (await notes.run(run.id))!;
  }

  IdeaSession ideaSession(
    List<List<Map<String, String>>> sent, {
    MemoryVault? keyVault,
  }) => IdeaSession(
    notes,
    ai,
    keyVault ?? vault,
    checkSource: (_, _) async {},
    scopeRevision: () => 1,
    available: () => true,
    requestFactory: () => ImmediateRequest(sent.add),
  );

  test('committed removals invalidate only matching cached bodies and issue no AI work', () async {
    final sent = <List<Map<String, String>>>[];
    final run = await makeRun();
    final companion = CompanionSession(
      ai,
      vault,
      requestFactory: () => ImmediateRequest(sent.add),
    );
    final ideas = ideaSession(sent);
    addTearDown(companion.dispose);
    addTearDown(ideas.dispose);
    companion.current = explanation;
    ideas.current = run;
    ideas.content = run.content;
    await clear('explanation', explanation.id);
    expect(companion.current, isNull);
    expect(ideas.current?.id, run.id);
    expect(ideas.content, run.content);
    await clear('idea_run', run.id);
    expect(ideas.current, isNull);
    expect(ideas.content, isEmpty);
    expect(ideas.error, contains('已清理'));
    expect(sent, isEmpty);
    expect(await ai.history(book), hasLength(1));
    expect(await notes.runs(book, ideaId: note.id), hasLength(1));
  });

  test('cleared explanation cannot be an empty answer in a follow-up or loaded context', () async {
    final sent = <List<Map<String, String>>>[];
    final companion = CompanionSession(
      ai,
      vault,
      requestFactory: () => ImmediateRequest(sent.add),
    );
    addTearDown(companion.dispose);
    await clear('explanation', explanation.id);
    await expectLater(
      companion.followUp(explanation, '为什么？'),
      throwsStateError,
    );
    await expectLater(
      ai.contextFor(explanation, settings, '为什么？'),
      throwsStateError,
    );
    expect(sent, isEmpty);
    expect(await ai.history(book), hasLength(1));
  });

  test(
    'explanation dependencies are rechecked after a delayed key lookup',
    () async {
      final delayed = DelayedVault();
      final sent = <List<Map<String, String>>>[];
      final companion = CompanionSession(
        ai,
        delayed,
        requestFactory: () => ImmediateRequest(sent.add),
      );
      addTearDown(companion.dispose);
      await companion.followUp(explanation, '为什么？');
      await delayed.ready.future;
      await clearDuringLookup('explanation', explanation.id);
      delayed.release.complete('synthetic-key');
      await until(() => !companion.busy);
      expect(sent, isEmpty);
      expect(companion.current?.error, contains('已手动清理'));
      expect((await ai.byId(explanation.id))!.content, isEmpty);
    },
  );

  test('ordinary idea follow-up rejects a cleared parent and permits a fresh discussion', () async {
    final sent = <List<Map<String, String>>>[];
    final ideas = ideaSession(sent);
    addTearDown(ideas.dispose);
    final run = await makeRun();
    await clear('idea_run', run.id);
    await expectLater(ideas.discuss(note, parent: run), throwsStateError);
    expect(sent, isEmpty);
    await ideas.discuss(note);
    expect(sent, hasLength(1));
    expect(ideas.status, 'complete');
    expect((await notes.run(run.id))!.content, isEmpty);
  });

  test('idea dependencies are rechecked after a delayed key lookup', () async {
    final delayed = DelayedVault();
    final sent = <List<Map<String, String>>>[];
    final ideas = ideaSession(sent, keyVault: delayed);
    addTearDown(ideas.dispose);
    final run = await makeRun();
    final work = ideas.discuss(note, parent: run);
    final failed = expectLater(work, throwsStateError);
    await delayed.ready.future;
    await clearDuringLookup('idea_run', run.id);
    delayed.release.complete('synthetic-key');
    await failed;
    expect(sent, isEmpty);
    expect((await notes.run(run.id))!.content, isEmpty);
    expect(await notes.runs(book, ideaId: note.id), hasLength(1));
  });

  test('explicit reader-edit discussion survives cleared AI while excluding its body and ancestry', () async {
    final sent = <List<Map<String, String>>>[];
    final ideas = ideaSession(sent);
    addTearDown(ideas.dispose);
    final summary = await makeRun(summary: true);
    final edit = await store.saveSummaryEdit(summary.id, '我自己的整理稿：银狐也许在犹豫');
    await clear('idea_run', summary.id);
    await expectLater(ideas.followSummary(summary, '继续分析'), throwsStateError);
    await ideas.followSummary(summary, '讨论我的整理稿', editId: edit.id);
    expect(sent, hasLength(1));
    final first = jsonEncode(sent.single);
    expect(first, contains('原稿正文已清理'));
    expect(first, contains('我自己的整理稿'));
    expect(first, contains(note.body));
    expect(first, isNot(contains(summary.content)));
    final child = ideas.current!;
    final snapshot = jsonDecode(child.snapshot) as Map;
    expect(snapshot['context'], isEmpty);
    expect(snapshot['readerEditOnly'], true);
    await ideas.followSummary(child, '接着讨论');
    expect(sent, hasLength(2));
    expect(jsonEncode(sent.last), isNot(contains(summary.content)));
    expect((await store.summaryEdit(edit.id))!.body, contains('我自己的整理稿'));
    expect((await notes.run(summary.id))!.content, isEmpty);
  });

  test(
    'cleared-summary reader edit cannot bypass the aggregate 24000-unit budget',
    () async {
      final sent = <List<Map<String, String>>>[];
      final ideas = ideaSession(sent);
      addTearDown(ideas.dispose);
      final summary = await makeRun(summary: true);
      final edit = await store.saveSummaryEdit(
        summary.id,
        List.filled(24001, '字').join(),
      );
      await clear('idea_run', summary.id);
      await expectLater(
        ideas.followSummary(summary, '讨论整理稿', editId: edit.id),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('24000'),
          ),
        ),
      );
      expect(sent, isEmpty);
      expect(await notes.runs(book), hasLength(1));
      expect((await store.usageTotals()).attempts, 0);
    },
  );

  test('independent reader origin uses current permission while legitimately stopping old AI ancestry', () async {
    final sent = <List<Map<String, String>>>[];
    final ideas = ideaSession(sent);
    addTearDown(ideas.dispose);
    final summary = await makeRun(summary: true);
    final edit = await store.saveSummaryEdit(summary.id, '自己的新整理稿');
    await clear('idea_run', summary.id);
    await ai.saveSettings(
      book,
      const CompanionSettings(profileId: 'offline', strict: true),
    );
    await store.saveTextFilters(book, [const TextFilterRule('广告文本')]);
    final access = IdeaHistoryAccess(
      notes,
      ai,
      checkSource: (_, _) async {},
      scopeRevision: () => 1,
    );
    expect(await access.runWarning(summary), isNotNull);
    expect(await access.summaryEditWarning(summary, edit.id), isNull);
    await ideas.followSummary(summary, '讨论新稿', editId: edit.id);
    final child = ideas.current!;
    expect(await access.runWarning(child), isNull);
    expect(historyDisplaySnapshot(child)['readerEditOnly'], false);
    expect(
      historyDisplaySnapshot(
        child,
        readerEditOriginVerified: true,
      )['readerEditOnly'],
      true,
    );
    expect(await requireReaderEditOrigin(notes, child), true);
    expect(sent, hasLength(1));
  });

  test('reader-edit origin still checks the current permissions of saved AI excerpts', () async {
    final quoted = await notes.add(
      book,
      '自己的猜测',
      [],
      explanationId: explanation.id,
      excerpt: '将清理的完整解释',
    );
    final sent = <List<Map<String, String>>>[];
    final ideas = ideaSession(sent);
    addTearDown(ideas.dispose);
    await ideas.summarize(book, [quoted.id]);
    final summary = ideas.current!;
    final edit = await store.saveSummaryEdit(summary.id, '读者自己的整理稿');
    await clear('idea_run', summary.id);
    await ai.saveSettings(
      book,
      const CompanionSettings(profileId: 'offline', strict: true),
    );
    final access = IdeaHistoryAccess(
      notes,
      ai,
      checkSource: (_, _) async {},
      scopeRevision: () => 1,
    );
    expect(await access.summaryEditWarning(summary, edit.id), isNotNull);
    await expectLater(
      ideas.followSummary(summary, '仍须检查出处', editId: edit.id),
      throwsStateError,
    );
    expect(sent, hasLength(1));
  });

  test('forged boundary flags, nonempty context and mismatching immutable edits are rejected', () async {
    final sent = <List<Map<String, String>>>[];
    final ideas = ideaSession(sent);
    addTearDown(ideas.dispose);
    final summary = await makeRun(summary: true);
    final edit = await store.saveSummaryEdit(summary.id, '真实的用户稿');
    await clear('idea_run', summary.id);
    await ideas.followSummary(summary, '开始独立讨论', editId: edit.id);
    final child = ideas.current!;
    final access = IdeaHistoryAccess(
      notes,
      ai,
      checkSource: (_, _) async {},
      scopeRevision: () => 1,
    );
    for (final mutation in <void Function(Map)>[
      (map) => map['readerEditOnly'] = 'true',
      (map) => map['context'] = [summary.id],
      (map) => (map['summaryEdit'] as Map)['body'] = '伪造的用户稿',
      (map) => (map['summaryEdit'] as Map)['created'] = '伪造的时间',
      (map) => (map['summaryEdit'] as Map)['id'] = edit.id + 1000,
    ]) {
      final forged = jsonDecode(child.snapshot) as Map;
      mutation(forged);
      await store.customStatement(
        'UPDATE idea_runs SET snapshot=? WHERE id=?',
        [jsonEncode(forged), child.id],
      );
      final current = (await notes.run(child.id))!;
      await expectLater(
        requireReaderEditOrigin(notes, current),
        throwsStateError,
      );
      expect(await access.runWarning(current), isNotNull);
      await expectLater(
        ideas.followSummary(current, '拒绝伪造起点'),
        throwsStateError,
      );
      expect(historyDisplaySnapshot(current)['readerEditOnly'], false);
    }
    expect(sent, hasLength(1));
  });

  test(
    'independent reader-edit evidence is rechecked after key lookup',
    () async {
      final initialSent = <List<Map<String, String>>>[];
      final initial = ideaSession(initialSent);
      addTearDown(initial.dispose);
      final summary = await makeRun(summary: true);
      final edit = await store.saveSummaryEdit(summary.id, '最初保存的稿件');
      await clear('idea_run', summary.id);
      await initial.followSummary(summary, '开始独立讨论', editId: edit.id);
      final child = initial.current!;
      final delayed = DelayedVault();
      final sent = <List<Map<String, String>>>[];
      final ideas = ideaSession(sent, keyVault: delayed);
      addTearDown(ideas.dispose);
      final work = ideas.followSummary(child, '继续独立讨论');
      final failed = expectLater(work, throwsStateError);
      await delayed.ready.future;
      await store.customStatement(
        'UPDATE idea_summary_edits SET body=? WHERE id=?',
        ['异步期间被改写的稿件', edit.id],
      );
      delayed.release.complete('synthetic-key');
      await failed;
      expect(sent, isEmpty);
      expect(await notes.runs(book), hasLength(2));
    },
  );

  test('backup validation applies the same independent-origin evidence before legacy fallback', () async {
    final sent = <List<Map<String, String>>>[];
    final ideas = ideaSession(sent);
    addTearDown(ideas.dispose);
    final summary = await makeRun(summary: true);
    final edit = await store.saveSummaryEdit(summary.id, '实际保存的稿件');
    await clear('idea_run', summary.id);
    await ideas.followSummary(summary, '生成独立起点', editId: edit.id);
    final child = ideas.current!;
    final temp = await Directory.systemTemp.createTemp(
      'bandu-reader-origin-backup-',
    );
    addTearDown(() => temp.delete(recursive: true));
    final file = '${temp.path}/snapshot.sqlite';
    await store.customStatement('VACUUM INTO ?', [file]);
    final raw = sqlite.sqlite3.open(file);
    try {
      expect(() => validateIdeaContexts(raw), returnsNormally);
      final forged = jsonDecode(child.snapshot) as Map;
      (forged['summaryEdit'] as Map)['body'] = '伪造稿件';
      raw.execute('UPDATE idea_runs SET snapshot=? WHERE id=?', [
        jsonEncode(forged),
        child.id,
      ]);
      expect(() => validateIdeaContexts(raw), throwsFormatException);
      raw.execute('UPDATE idea_runs SET snapshot=? WHERE id=?', [
        child.snapshot,
        child.id,
      ]);
      raw.execute(
        "DELETE FROM removed_generated WHERE kind='idea_run' AND row_id=?",
        [summary.id],
      );
      expect(() => validateIdeaContexts(raw), throwsFormatException);
    } finally {
      raw.close();
    }
  });
}
