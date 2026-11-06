import 'dart:convert';
import 'dart:async';

import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/task_routes.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/core/text_filter_policy.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/ideas/repository.dart';
import 'package:bandu_reader/ideas/session.dart';
import 'package:bandu_reader/ideas/summary_context.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

import 'ai_repository_test.dart' show MemoryVault;
import 'conversation_test.dart' show ImmediateRequest, DelayedVault;

class _DelayedNotes extends IdeaRepository {
  _DelayedNotes(super.store, this.parent);
  final int parent;
  final ready = Completer<void>(), release = Completer<void>();
  @override
  Future<IdeaRun?> run(int id) async {
    if (id == parent) {
      if (!ready.isCompleted) ready.complete();
      await release.future;
    }
    return super.run(id);
  }
}

void main() {
  late ReaderStore store;
  late IdeaRepository notes;
  late AiRepository ai;
  late IdeaSession session;
  late int book;
  late Idea note;
  late List<List<Map<String, String>>> sent;
  var allowed = true, revision = 0;
  IdeaSession make({MemoryVault? vault}) => IdeaSession(
    notes,
    ai,
    vault ?? (MemoryVault()..values['one'] = 'synthetic-only'),
    checkSource: (_, _) async {
      if (!allowed) throw StateError('范围收紧');
    },
    scopeRevision: () => revision,
    available: () => true,
    requestFactory: () => ImmediateRequest(sent.add),
  );
  Future<IdeaRun> summarize() async {
    await session.summarize(book, [note.id]);
    return session.current!;
  }

  setUp(() async {
    store = ReaderStore.forTest(NativeDatabase.memory());
    notes = IdeaRepository(store);
    ai = AiRepository(store);
    book = await store.addBook('合成银狐', '/synthetic.txt');
    await store.addBlocks(book, [const TextBlock(0, 0, '银狐在桥边。')]);
    await ai.saveProfile(
      const ApiProfile(
        id: 'one',
        name: '离线',
        baseUrl: 'https://example.invalid',
        model: 'offline',
        isDefault: true,
      ),
    );
    await ai.saveSettings(book, const CompanionSettings(profileId: 'one'));
    note = await notes.add(book, '原始猜想，不能替换', ['假设']);
    sent = [];
    allowed = true;
    revision = 0;
    session = make();
  });
  tearDown(() async {
    session.dispose();
    await store.close();
  });

  test(
    'source pause invalidates regeneration while its parent is still loading',
    () async {
      final root = await summarize();
      await session.followSummary(root, '旧分支');
      final child = session.current!, before = sent.length;
      session.dispose();
      final delayed = _DelayedNotes(store, root.id);
      session = IdeaSession(
        delayed,
        ai,
        MemoryVault()..values['one'] = 'synthetic-only',
        checkSource: (_, _) async {},
        scopeRevision: () => 0,
        available: () => true,
        requestFactory: () => ImmediateRequest(sent.add),
      );
      final running = session.regenerate(child);
      await delayed.ready.future;
      session.pauseBook(book);
      delayed.release.complete();
      await expectLater(running, throwsStateError);
      expect(sent.length, before);
      await session.regenerate(child);
      expect(sent.length, before + 1);
      expect(session.current!.status, 'complete');
    },
  );

  test('summary follow-up selects one branch and preserves sibling replies and originals', () async {
    final root = await summarize();
    await session.followSummary(root, '分支甲');
    final a = session.current!;
    await session.followSummary(root, '分支乙');
    final b = session.current!;
    await session.followSummary(a, '接续甲');
    final child = session.current!;
    final message = jsonEncode(sent.last);
    expect(message, contains('分支甲'));
    expect(message, isNot(contains('分支乙')));
    expect(child.parentId, a.id);
    expect(child.ideaId, isNull);
    expect(child.kind, 'summary');
    expect((await notes.run(b.id))!.question, '分支乙');
    expect((await notes.run(root.id))!.content, root.content);
    expect((await notes.runs(book)).length, 4);
    expect((await notes.byId(note.id))!.body, note.body);
  });
  test(
    'editing and archiving a note never changes the selected summary snapshot',
    () async {
      final root = await summarize();
      await notes.edit(note.id, title: '新标题', body: '后来才写的新点子', tags: ['新标签']);
      await notes.archive(note.id, true);
      await session.followSummary(root, '继续旧快照');
      expect(jsonEncode(sent.last), contains('原始猜想，不能替换'));
      expect(jsonEncode(sent.last), isNot(contains('后来才写的新点子')));
      expect(summarySnapshotNotes(session.current!).single.body, note.body);
      expect((await notes.byId(note.id))!.deleted, true);
    },
  );
  test('saved reader edit is frozen, labelled as subjective, and regeneration retains the selected edit', () async {
    final root = await summarize();
    final edit = await store.saveSummaryEdit(root.id, '读者整理第一稿');
    await session.followSummary(root, '检查整理稿', editId: edit.id);
    final first = session.current!;
    expect(jsonEncode(sent.last), contains('读者整理第一稿'));
    expect(sent.last.first['content'], contains('不能当作原文'));
    expect(summaryReaderEdit(first)!['id'], edit.id);
    await store.saveSummaryEdit(root.id, '后来另存的第二稿');
    await session.regenerate(first);
    expect(session.current!.id, isNot(first.id));
    expect(session.current!.parentId, root.id);
    expect(jsonEncode(sent.last), contains('读者整理第一稿'));
    expect(jsonEncode(sent.last), isNot(contains('后来另存的第二稿')));
    expect((await notes.run(first.id))!.content, first.content);
    expect((await notes.run(root.id))!.content, root.content);
  });
  test('an edit from another summary is rejected before dispatch', () async {
    final root = await summarize(), other = await summarize();
    final edit = await store.saveSummaryEdit(other.id, '另一个总结的整理稿');
    final before = sent.length;
    await expectLater(
      session.followSummary(root, '错误来源', editId: edit.id),
      throwsStateError,
    );
    expect(sent.length, before);
    expect((await notes.runs(book)).length, 2);
  });
  test('strict mode rejects a relaxed summary branch, including old ancestors beyond retained messages', () async {
    var parent = await summarize();
    final root = parent;
    for (var n = 0; n < 15; n++) {
      final child = await notes.createRun(
        bookId: book,
        parentId: parent.id,
        kind: 'summary',
        question: '旧问题$n',
        snapshot: root.snapshot,
        settings: root.settings,
        model: 'offline',
      );
      await notes.output(child.id, '旧回答$n', 'complete', '', null);
      parent = (await notes.run(child.id))!;
    }
    await session.followSummary(parent, '只带最近十二条');
    expect((jsonDecode(session.current!.snapshot) as Map)['omitted'], true);
    expect(
      (jsonDecode(session.current!.snapshot) as Map)['context'].length,
      12,
    );
    await store.customStatement('UPDATE idea_runs SET settings=? WHERE id=?', [
      jsonEncode(const CompanionSettings(strict: false).toJson()),
      root.id,
    ]);
    final before = sent.length;
    await expectLater(
      session.followSummary(parent, '仍然审计远祖'),
      throwsStateError,
    );
    expect(sent.length, before);
  });
  test(
    'removing filters still invalidates old filtered summary context',
    () async {
      await store.saveTextFilters(book, [const TextFilterRule('广告')]);
      final root = await summarize();
      await store.saveTextFilters(book, []);
      final before = sent.length;
      await expectLater(
        session.followSummary(root, '不复用旧过滤上下文'),
        throwsStateError,
      );
      expect(sent.length, before);
    },
  );
  test('quoted AI source is checked against the current strict reading range again', () async {
    final origin = await ai.create(
      await store.selection(book, 0, 3),
      (await ai.profiles()).single,
      const CompanionSettings(profileId: 'one'),
    );
    await ai.save(origin.update(content: '可能是守桥者', status: 'complete'));
    note = await notes.add(
      book,
      '只是猜想',
      [],
      explanationId: origin.id,
      excerpt: '可能是守桥者',
    );
    final root = await summarize();
    allowed = false;
    final before = sent.length;
    await expectLater(session.followSummary(root, '范围已收紧'), throwsStateError);
    expect(sent.length, before);
  });
  test('a reading-scope change while waiting for the key prevents dispatch and keeps the question draft', () async {
    final root = await summarize();
    final before = sent.length;
    session.dispose();
    final vault = DelayedVault();
    session = make(vault: vault);
    await notes.saveDraft('summary:$book', '不能清空的草稿');
    final task = session.followSummary(root, '尚未发出的追问');
    final checked = expectLater(task, throwsStateError);
    await vault.ready.future;
    revision++;
    vault.release.complete('synthetic-only');
    await checked;
    expect(sent.length, before);
    expect(await notes.draft('summary:$book'), '不能清空的草稿');
    expect((await notes.runs(book)).length, 1);
  });
  test(
    'deleting the selected saved edit during key lookup prevents dispatch',
    () async {
      final root = await summarize();
      final edit = await store.saveSummaryEdit(root.id, '已保存的整理稿');
      session.dispose();
      final vault = DelayedVault();
      session = make(vault: vault);
      final before = sent.length;
      final task = session.followSummary(root, '检查', editId: edit.id);
      final checked = expectLater(task, throwsStateError);
      await vault.ready.future;
      await store.customStatement('DELETE FROM idea_summary_edits WHERE id=?', [
        edit.id,
      ]);
      vault.release.complete('synthetic-only');
      await checked;
      expect(sent.length, before);
      expect((await notes.runs(book)).length, 1);
    },
  );
  test('oversized or empty selected answers are rejected instead of silently omitting the parent', () async {
    final root = await summarize();
    final before = sent.length;
    for (final body in ['', '字' * 24001]) {
      await notes.output(root.id, body, 'complete', '', null);
      await expectLater(
        session.followSummary((await notes.run(root.id))!, '讨论'),
        throwsStateError,
      );
    }
    expect(sent.length, before);
    expect((await notes.runs(book)).length, 1);
  });
  test(
    'malformed note identity and substituted summary rows are rejected',
    () async {
      final root = await summarize();
      final before = sent.length;
      final snap = jsonDecode(root.snapshot) as Map<String, dynamic>;
      (snap['notes'] as List).single['book'] = book + 1;
      await store.customStatement(
        'UPDATE idea_runs SET snapshot=? WHERE id=?',
        [jsonEncode(snap), root.id],
      );
      // The async dispatch still rejects a stale row before sending.
      await expectLater(session.followSummary(root, '过期对象'), throwsStateError);
      await Future<void>.delayed(Duration.zero);
      expect(
        () => summarySnapshotNotes(
          (IdeaRun(
            root.id,
            book,
            null,
            null,
            'summary',
            root.question,
            jsonEncode(snap),
            root.settings,
            root.model,
            root.created,
            root.content,
            root.status,
            '',
            null,
          )),
        ),
        throwsStateError,
      );
      expect(sent.length, before);
    },
  );
  test('summary follow-ups use discussion model, prompts, mode and usage task while initial summaries retain their route', () async {
    await ai.saveSettings(
      book,
      const CompanionSettings(
        profileId: 'one',
        ideaMode: '质疑检查',
        taskRoutes: {
          AiTask.ideaSummary: AiTaskRoute(model: 'summary-offline'),
          AiTask.ideaDiscussion: AiTaskRoute(model: 'discussion-offline'),
        },
        taskPrompts: {
          AiTask.ideaSummary: 'summary-preference-only',
          AiTask.ideaDiscussion: 'discussion-preference-only',
        },
      ),
    );
    final root = await summarize();
    expect(root.model, 'summary-offline');
    expect(jsonEncode(sent.last), contains('summary-preference-only'));
    await session.followSummary(root, '继续质疑这个总结');
    expect(session.current!.model, 'discussion-offline');
    expect(jsonEncode(sent.last), contains('discussion-preference-only'));
    expect(jsonEncode(sent.last), isNot(contains('summary-preference-only')));
    expect(sent.last.first['content'], contains('讨论倾向：质疑检查'));
    final rows = await store
        .customSelect('SELECT task FROM ai_usage_attempts ORDER BY id')
        .get();
    expect(rows.map((r) => r.read<String>('task')).toList(), [
      'ideaSummary',
      'ideaDiscussion',
    ]);
  });
}
