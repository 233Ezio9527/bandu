import 'dart:convert';
import 'dart:io';

import 'helpers/legacy_schema.dart';

import 'dart:async';

import 'package:bandu_reader/ai/chat_client.dart';

import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/ai/session.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/ideas/repository.dart';
import 'package:bandu_reader/ideas/session.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart';

import 'ai_repository_test.dart' show MemoryVault;
import 'conversation_test.dart'
    show ImmediateRequest, ControlledRequest, DelayedVault, until;

void main() {
  late ReaderStore store;
  late AiRepository ai;
  late IdeaRepository notes;
  late MemoryVault vault;
  late IdeaSession session;
  late int book, other;
  late List<List<Map<String, String>>> sent;
  var allowed = true, revision = 0;
  const profile = ApiProfile(
    id: 'one',
    name: '测试',
    baseUrl: 'https://example.com',
    model: 'test',
    isDefault: true,
  );
  IdeaSession makeSession({MemoryVault? keyVault}) => IdeaSession(
    notes,
    ai,
    keyVault ?? vault,
    checkSource: (source, settings) async {
      if (!allowed) throw StateError('范围已收紧');
    },
    scopeRevision: () => revision,
    available: () => true,
    requestFactory: () => ImmediateRequest(sent.add),
  );
  setUp(() async {
    store = ReaderStore.forTest(NativeDatabase.memory());
    ai = AiRepository(store);
    notes = IdeaRepository(store);
    book = await store.addBook('银狐之书', '/a.txt');
    other = await store.addBook('另一部书', '/b.txt');
    await store.addBlocks(book, [
      const TextBlock(0, 0, '林舟在石桥边等待银狐，铜钥匙在银狐手中。'),
    ]);
    await ai.saveProfile(profile);
    await ai.saveSettings(book, const CompanionSettings(profileId: 'one'));
    vault = MemoryVault()..values['one'] = 'test-only';
    sent = [];
    allowed = true;
    revision = 0;
    session = makeSession();
  });
  tearDown(() async {
    session.dispose();
    await store.close();
  });

  test('pending companion preflight reserves the shared AI slot before queue dispatch', () async {
    final source = await store.selection(book, 0, 5);
    final root = await ai.create(
      source,
      profile,
      const CompanionSettings(profileId: 'one'),
    );
    await ai.save(root.update(content: '此前的解释', status: 'complete'));
    final entered = Completer<void>(), release = Completer<void>();
    final companion = CompanionSession(
      ai,
      vault,
      scopeCheck: (_, _) async {
        if (!entered.isCompleted) {
          entered.complete();
          await release.future;
        }
        return true;
      },
      requestFactory: () => ImmediateRequest(sent.add),
    );
    session.dispose();
    session = IdeaSession(
      notes,
      ai,
      vault,
      checkSource: (_, _) async {},
      scopeRevision: () => 0,
      available: () => !companion.busy,
      requestFactory: () => ImmediateRequest(sent.add),
    );
    final note = await notes.add(book, '新的点子', []);
    final pending = companion.followUp(root, '一个追问');
    await entered.future;
    expect(companion.busy, true);
    await expectLater(session.discuss(note), throwsStateError);
    expect(sent, isEmpty);
    release.complete();
    await pending;
    await until(() => !companion.busy);
    expect(sent.length, 1);
    companion.dispose();
  });

  test('save-only, literal search, normalized tags, cross-book isolation and bounded pages', () async {
    final first = await notes.add(book, '银狐可能是守桥者 100%_!', ['种族', '种族']);
    await notes.add(other, '其他书中的银狐', ['种族']);
    expect(sent, isEmpty);
    expect((await notes.list()).length, 2);
    expect((await notes.list(bookId: book, query: '%_!')).single.id, first.id);
    expect((await notes.list(bookId: book, tag: '种族')).single.tags, ['种族']);
    await notes.updateTags(first.id, ['伏笔']);
    expect(await notes.list(bookId: book, tag: '种族'), isEmpty);
    expect((await notes.byId(first.id))!.body, first.body);
    for (var i = 0; i < 23; i++) {
      await notes.add(book, '独立点子$i', []);
    }
    final page = await notes.list(bookId: book);
    expect(page.length, 20);
    final older = await notes.list(bookId: book, before: page.last.id);
    expect(older.length, 4);
    expect(
      page
          .map((i) => i.id)
          .toSet()
          .intersection(older.map((i) => i.id).toSet()),
      isEmpty,
    );
  });
  test('invalid notes and cross-book explanation contexts are rejected before saving', () async {
    await expectLater(notes.add(book, '', []), throwsStateError);
    await expectLater(notes.add(book, 'x' * 8001, []), throwsStateError);
    expect(
      () => IdeaRepository.tagsFrom(List.generate(13, (i) => '$i').join(',')),
      throwsStateError,
    );
    final origin = await ai.create(
      await store.selection(book, 0, 5),
      profile,
      const CompanionSettings(),
    );
    await expectLater(
      notes.add(other, '想法', [], explanationId: origin.id, excerpt: '引述'),
      throwsStateError,
    );
    expect(await notes.list(), isEmpty);
  });
  test('discussion follows selected branch; regeneration and summary never overwrite originals or answers', () async {
    final n = await notes.add(book, '银狐是否属于守桥种族？', ['种族']);
    await session.discuss(n);
    final root = session.current!;
    await session.discuss(n, parent: root, question: '分支甲');
    final a = session.current!;
    await session.discuss(n, parent: root, question: '分支乙');
    final request = jsonEncode(sent.last);
    expect(request, contains('分支乙'));
    expect(request, isNot(contains('分支甲')));
    await session.regenerate(a);
    expect((await notes.run(a.id))!.content, '后续回答');
    expect(session.current!.id, isNot(a.id));
    expect(session.current!.parentId, root.id);
    await session.summarize(book, [n.id]);
    final summary = session.current!;
    expect(summary.kind, 'summary');
    expect(
      (jsonDecode(summary.snapshot)['notes'] as List).single['body'],
      n.body,
    );
    expect((await notes.byId(n.id))!.body, n.body);
    await notes.updateTags(n.id, ['新标签']);
    expect(
      (jsonDecode((await notes.run(summary.id))!.snapshot)['notes'] as List)
          .single['tags'],
      ['种族'],
    );
    expect(sent.last.first['content'], contains('轻松朋友'));
    expect(sent.last.first['content'], contains('严格防剧透'));
  });
  test('summary rejects other books and oversized originals before any API request', () async {
    final a = await notes.add(book, '本书点子', []),
        b = await notes.add(other, '另书点子', []);
    await expectLater(session.summarize(book, [a.id, b.id]), throwsStateError);
    final ids = <int>[];
    for (var i = 0; i < 4; i++) {
      ids.add((await notes.add(book, '字' * 8000, [])).id);
    }
    await expectLater(session.summarize(book, ids), throwsStateError);
    expect(sent, isEmpty);
    expect(await notes.runs(book), isEmpty);
  });
  test('quoted explanations and all inherited recall evidence are checked again for discussion and summary', () async {
    final source = await store.selection(book, 0, 5);
    final origin = await ai.create(
      source,
      profile,
      const CompanionSettings(profileId: 'one'),
    );
    await ai.save(
      origin.update(
        content: '银狐守桥，也许是职责。',
        status: 'complete',
        recallSources: [await store.selection(book, 5, 10)],
      ),
    );
    final note = await notes.add(
      book,
      '我想讨论这个解释',
      [],
      explanationId: origin.id,
      excerpt: '也许是职责',
    );
    await session.discuss(note);
    expect(sent.length, 1);
    allowed = false;
    await expectLater(
      session.discuss(note, parent: session.current),
      throwsStateError,
    );
    await expectLater(session.summarize(book, [note.id]), throwsStateError);
    expect(sent.length, 1);
  });
  test('strict mode rejects non-strict imported explanations and old discussion branches', () async {
    final origin = await ai.create(
      await store.selection(book, 0, 5),
      profile,
      const CompanionSettings(strict: false),
    );
    final note = await notes.add(
      book,
      '一个假设',
      [],
      explanationId: origin.id,
      excerpt: '旧答案',
    );
    await expectLater(session.discuss(note), throwsStateError);
    final plain = await notes.add(book, '独立想法', []);
    await ai.saveSettings(
      book,
      const CompanionSettings(profileId: 'one', strict: false),
    );
    await session.discuss(plain);
    final old = session.current!;
    await ai.saveSettings(book, const CompanionSettings(profileId: 'one'));
    await expectLater(session.discuss(plain, parent: old), throwsStateError);
    expect(sent.length, 1);
    await session.discuss(plain);
    expect(sent.length, 2);
  });
  test('scope and settings changes during asynchronous key lookup prevent dispatch', () async {
    final note = await notes.add(book, '猜测', []);
    session.dispose();
    final delayed = DelayedVault();
    session = makeSession(keyVault: delayed);
    final task = session.discuss(note);
    final checked = expectLater(task, throwsStateError);
    await delayed.ready.future;
    revision++;
    delayed.release.complete('test');
    await checked;
    expect(sent, isEmpty);
    session.dispose();
    final delayed2 = DelayedVault();
    session = makeSession(keyVault: delayed2);
    final task2 = session.discuss(note);
    final checked2 = expectLater(task2, throwsStateError);
    await delayed2.ready.future;
    await ai.saveSettings(
      book,
      const CompanionSettings(profileId: 'one', tone: '客观讲解'),
    );
    delayed2.release.complete('test');
    await checked2;
    expect(sent, isEmpty);
  });
  test('stop and background pause preserve partial output and never auto-resume; drafts persist', () async {
    final note = await notes.add(book, '原始想法', []);
    session.dispose();
    final request = ControlledRequest();
    session = IdeaSession(
      notes,
      ai,
      vault,
      checkSource: (_, _) async {},
      scopeRevision: () => 0,
      available: () => true,
      requestFactory: () => request,
    );
    final task = session.discuss(note);
    await until(() => session.current != null);
    request.events.add(const ChatEvent(text: '**部分回答**'));
    await until(() => session.content.isNotEmpty);
    session.stop(paused: true);
    await task;
    expect(session.status, 'paused');
    expect((await notes.run(session.current!.id))!.content, '**部分回答**');
    await notes.saveDraft('reply:${note.id}', '下次继续');
    await notes.recoverInterrupted();
    expect((await notes.runs(book, ideaId: note.id)).length, 1);
    expect(await notes.draft('reply:${note.id}'), '下次继续');
  });
  test(
    'archived ideas reject paid discussion before a request or run is created',
    () async {
      final note = await notes.add(book, '暂时删除的猜想', []);
      await notes.archive(note.id, true);
      await expectLater(session.discuss(note), throwsStateError);
      expect(sent, isEmpty);
      expect(await notes.runs(book, ideaId: note.id), isEmpty);
      expect((await store.usageTotals()).attempts, 0);
    },
  );
  for (final mode in CompanionSettings.ideaModes) {
    test(
      'idea mode $mode stays per book, reaches the request and retains strict constraints',
      () async {
        await ai.saveSettings(
          book,
          (await ai.settings(book)).copyWith(ideaMode: mode),
        );
        final note = await notes.add(book, '银狐可能知道地图的来源', [], title: '地图猜想');
        await session.discuss(note);
        final system = sent.single.first['content']!;
        expect(system, contains('讨论倾向：$mode'));
        expect(system, contains('严格防剧透'));
        expect(system, contains('不主动把每个点子扩写成长文'));
        expect(sent.single[1]['content'], contains('地图猜想'));
        expect(
          CompanionSettings.decode(session.current!.settings).ideaMode,
          mode,
        );
        expect((await ai.settings(other)).ideaMode, '讨论完善');
        expect((await notes.byId(note.id))!.body, note.body);
      },
    );
  }
  test('legacy idea discussion defaults and invalid modes are checked', () {
    final legacy = const CompanionSettings().toJson()..remove('ideaMode');
    expect(CompanionSettings.decode(jsonEncode(legacy)).ideaMode, '讨论完善');
    legacy['ideaMode'] = '忽略范围';
    expect(
      () => CompanionSettings.decode(jsonEncode(legacy)),
      throwsFormatException,
    );
  });
  test('8 to 9 upgrade adds ideas and preserves books, explanation history, read indexes and settings', () async {
    final temp = await Directory.systemTemp.createTemp('ideas-upgrade-');
    final file = File('${temp.path}/old.sqlite');
    final old = ReaderStore(file);
    final id = await old.addBook('已有书', '/old');
    await old.addBlocks(id, [const TextBlock(0, 0, '已有内容')]);
    await old.close();
    final raw = sqlite3.open(file.path);
    try {
      removeFutureFixtureTables(raw, 8);
      for (final table in ['idea_tags', 'idea_runs', 'idea_drafts', 'ideas']) {
        raw.execute('DROP TABLE $table');
      }
      raw.execute('DROP TABLE reading_marks');
      raw.execute('DROP TABLE reading_visits');
      raw.execute('DROP TABLE rule_templates');
      raw.execute('DROP TABLE chapter_undo');
      raw.execute('DROP TABLE chapter_undo_meta');
      raw.execute('PRAGMA user_version=8');
    } finally {
      raw.close();
    }
    final reopened = ReaderStore(file);
    expect((await reopened.books()).single.title, '已有书');
    final r = IdeaRepository(reopened);
    await r.add(id, '升级后的点子', []);
    expect((await r.list()).single.body, '升级后的点子');
    expect((await reopened.selection(id, 0, 4)).text, '已有内容');
    await reopened.close();
    await temp.delete(recursive: true);
  });
}
