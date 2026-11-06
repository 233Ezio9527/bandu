import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'helpers/legacy_schema.dart';

import 'package:bandu_reader/ai/chat_client.dart';
import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/ai/session.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/migration_snapshot.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart';

import 'ai_repository_test.dart' show MemoryVault;

class ControlledRequest extends ChatRequest {
  final events = StreamController<ChatEvent>();
  @override
  Stream<ChatEvent> stream(
    ApiProfile profile,
    String key,
    List<Map<String, String>> messages, {
    Uri? testEndpoint,
  }) => events.stream;
  @override
  void cancel() {
    super.cancel();
    unawaited(events.close());
  }
}

class ImmediateRequest extends ChatRequest {
  ImmediateRequest(this.capture);
  final void Function(List<Map<String, String>>) capture;
  @override
  Stream<ChatEvent> stream(
    ApiProfile profile,
    String key,
    List<Map<String, String>> messages, {
    Uri? testEndpoint,
  }) async* {
    capture(messages);
    yield const ChatEvent(text: '后续回答');
    yield const ChatEvent(usage: 10, finish: 'stop');
  }
}

class DelayedVault extends MemoryVault {
  final ready = Completer<void>();
  final release = Completer<String?>();
  @override
  Future<String?> read(String id) {
    if (!ready.isCompleted) ready.complete();
    return release.future;
  }
}

Future<void> until(bool Function() condition) async {
  for (var i = 0; i < 300 && !condition(); i++) {
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  expect(condition(), true);
}

void main() {
  late Directory temp;
  late ReaderStore store;
  late AiRepository repository;
  late SourceSelection source;
  late AiExplanation root;
  late int book;
  const profile = ApiProfile(
    id: 'one',
    name: '测试',
    baseUrl: 'https://example.com',
    model: 'test',
    isDefault: true,
  );
  const settings = CompanionSettings(profileId: 'one');
  setUp(() async {
    temp = await Directory.systemTemp.createTemp('bandu-topic-');
    store = ReaderStore(File('${temp.path}/reader.sqlite'));
    repository = AiRepository(store);
    book = await store.addBook('话题测试', 'test.txt');
    await store.addBlocks(book, [const TextBlock(0, 0, '小鹿招呼同伴离开河岸。这里是测试原文。')]);
    source = await store.selection(book, 0, 11);
    await repository.saveProfile(profile);
    await repository.saveSettings(book, settings);
    root = await repository.create(source, profile, settings);
    root = root.update(content: '原始解释', status: 'complete');
    await repository.save(root);
  });
  tearDown(() async {
    await store.close();
    await temp.delete(recursive: true);
  });

  test('source pause removes only matching queued work and leaves another active book running', () async {
    final other = await store.addBook('另一本书', 'other.txt');
    await store.addBlocks(other, [const TextBlock(0, 0, '另一本书的原文。')]);
    final otherSource = await store.selection(other, 0, 5);
    final vault = MemoryVault();
    await vault.write('one', 'fake-key');
    final request = ControlledRequest();
    final session = CompanionSession(
      repository,
      vault,
      scopeCheck: (_, _) async => true,
      requestFactory: () => request,
    );
    final running = session.explain(otherSource, settings);
    await until(() => session.current != null);
    final queued = await session.followUp(root, '等待中的旧书追问');
    expect(session.queued.single.id, queued.id);
    await session.pauseBook(book);
    expect(session.queued, isEmpty);
    expect(request.cancelled, false);
    expect((await repository.byId(queued.id))!.status, 'paused');
    request.events.add(const ChatEvent(text: '另一书继续完成', finish: 'stop'));
    await request.events.close();
    await running;
    expect(session.current!.content, '另一书继续完成');
    expect(session.current!.status, 'complete');
    session.dispose();
  });

  test(
    'source pause cancels pre-dispatch work and a manual retry still works',
    () async {
      final vault = DelayedVault();
      var dispatched = 0;
      final session = CompanionSession(
        repository,
        vault,
        scopeCheck: (_, _) async => true,
        requestFactory: () => ImmediateRequest((_) => dispatched++),
      );
      final running = session.explain(source, settings);
      await vault.ready.future;
      await session.pauseBook(book);
      vault.release.complete('fake-key');
      await running;
      expect(dispatched, 0);
      await session.explain(source, settings);
      expect(dispatched, 1);
      expect(session.current!.status, 'complete');
      session.dispose();
    },
  );

  test('version ancestry isolates sibling branches and regeneration preserves old replies', () async {
    final a = await repository.create(
      source,
      profile,
      settings,
      replyTo: root.id,
      question: '分支一',
    );
    await repository.save(a.update(content: '分支一回答', status: 'complete'));
    final b = await repository.create(
      source,
      profile,
      settings,
      replyTo: root.id,
      question: '分支二',
    );
    await repository.save(b.update(content: '分支二回答', status: 'complete'));
    final revised = await repository.create(
      source,
      profile,
      settings,
      parentId: a.id,
    );
    expect(revised.replyTo, root.id);
    expect(revised.question, '分支一');
    expect(revised.topic, root.id);
    await repository.save(
      revised.update(content: '分支一新版本', status: 'complete'),
    );
    final context = await repository.contextFor(revised, settings, '接着说');
    expect(context.ids, [root.id, revised.id]);
    final text = jsonEncode(context.messages);
    expect(text, contains('分支一新版本'));
    expect(text, isNot(contains('分支二回答')));
    expect(text, isNot(contains('分支一回答')));
    expect((await repository.byId(a.id))!.content, '分支一回答');
    expect((await repository.history(book, topic: root.id)).length, 4);
    await repository.saveDraft(root.id, '未发出的想法');
    expect(await repository.draft(root.id), '未发出的想法');
  });

  test(
    'follow-up persists source, question and exact context version IDs',
    () async {
      final vault = MemoryVault();
      await vault.write('one', 'fake-key');
      final calls = <List<Map<String, String>>>[];
      final session = CompanionSession(
        repository,
        vault,
        scopeProvider: () => source,
        requestFactory: () => ImmediateRequest(calls.add),
      );
      final reply = await session.followUp(root, '为什么这样理解？');
      await until(() => !session.busy);
      final result = (await repository.byId(reply.id))!;
      expect(result.status, 'complete');
      expect(result.replyTo, root.id);
      expect(result.contextIds, [root.id]);
      expect(result.source.text, source.text);
      expect(calls.single.last['content'], '为什么这样理解？');
      expect(
        calls.single.where((m) => m['role'] == 'assistant').single['content'],
        '原始解释',
      );
      session.dispose();
    },
  );

  test('strict scope rejects old history and non-strict ancestors without a request', () async {
    final vault = MemoryVault();
    await vault.write('one', 'fake');
    var calls = 0;
    SourceSelection? scope;
    final session = CompanionSession(
      repository,
      vault,
      scopeProvider: () => scope,
      requestFactory: () => ImmediateRequest((_) {
        calls++;
      }),
    );
    await expectLater(session.followUp(root, '继续'), throwsStateError);
    scope = source;
    final loose = await repository.create(
      source,
      profile,
      const CompanionSettings(profileId: 'one', strict: false),
    );
    await repository.save(
      loose.update(content: '可能含后文的旧回答', status: 'complete'),
    );
    await expectLater(session.followUp(loose, '继续'), throwsStateError);
    expect(calls, 0);
    session.dispose();
  });

  test(
    'queued follow-ups wait for their parent and use completed parent output',
    () async {
      final vault = MemoryVault();
      await vault.write('one', 'fake');
      final first = ControlledRequest();
      var created = 0;
      final calls = <List<Map<String, String>>>[];
      final session = CompanionSession(
        repository,
        vault,
        scopeProvider: () => source,
        requestFactory: () =>
            created++ == 0 ? first : ImmediateRequest(calls.add),
      );
      final one = await session.followUp(root, '问题一');
      await until(() => session.current?.id == one.id);
      final two = await session.followUp(one, '问题二');
      expect(created, 1);
      expect(session.queued.single.id, two.id);
      first.events.add(const ChatEvent(text: '第一条完整回答'));
      first.events.add(const ChatEvent(finish: 'stop'));
      await first.events.close();
      await until(() => !session.busy);
      expect(created, 2);
      expect(calls.single.map((m) => m['content']).join(), contains('第一条完整回答'));
      expect((await repository.byId(two.id))!.contextIds, [root.id, one.id]);
      session.dispose();
    },
  );

  test('leaving strict source pauses a queued request while old generation completes', () async {
    final vault = MemoryVault();
    await vault.write('one', 'fake');
    final first = ControlledRequest();
    var created = 0;
    SourceSelection? scope = source;
    final session = CompanionSession(
      repository,
      vault,
      scopeProvider: () => scope,
      requestFactory: () {
        created++;
        return first;
      },
    );
    final one = await session.followUp(root, '问题一');
    await until(() => session.current?.id == one.id);
    final two = await session.followUp(one, '排队的问题');
    scope = null;
    first.events.add(const ChatEvent(text: '保留旧页面回答'));
    first.events.add(const ChatEvent(finish: 'stop'));
    await first.events.close();
    await until(() => !session.busy);
    expect((await repository.byId(one.id))!.status, 'complete');
    expect((await repository.byId(two.id))!.status, 'paused');
    expect(created, 1);
    session.dispose();
  });

  test(
    'background stop preserves partial text and pauses the whole queue',
    () async {
      final vault = MemoryVault();
      await vault.write('one', 'fake');
      final first = ControlledRequest();
      var created = 0;
      final session = CompanionSession(
        repository,
        vault,
        scopeProvider: () => source,
        requestFactory: () {
          created++;
          return first;
        },
      );
      final one = await session.followUp(root, '问题一');
      await until(() => session.current?.id == one.id);
      first.events.add(const ChatEvent(text: '已收到部分'));
      await until(() => session.current?.content.isNotEmpty ?? false);
      final two = await session.followUp(one, '问题二');
      await session.stop(paused: true);
      await until(() => !session.busy);
      expect((await repository.byId(one.id))!.content, '已收到部分');
      expect((await repository.byId(one.id))!.status, 'paused');
      expect((await repository.byId(two.id))!.status, 'paused');
      expect(created, 1);
      session.dispose();
    },
  );

  test(
    'long branch context is bounded without altering saved versions',
    () async {
      var anchor = root;
      for (var i = 0; i < 16; i++) {
        final reply = await repository.create(
          source,
          profile,
          settings,
          replyTo: anchor.id,
          question: '问题$i',
        );
        anchor = reply.update(
          content: '长回答$i${'文' * 3000}',
          status: 'complete',
        );
        await repository.save(anchor);
      }
      final context = await repository.contextFor(anchor, settings, '最新问题');
      expect(context.truncated, true);
      expect(context.ids.length, lessThanOrEqualTo(12));
      expect(
        context.messages
            .map((m) => m['content']!.length)
            .fold(0, (a, b) => a + b),
        lessThan(26000),
      );
      expect((await repository.byId(root.id))!.content, '原始解释');
    },
  );

  test(
    'scope is checked again after asynchronous credential loading',
    () async {
      final vault = DelayedVault();
      SourceSelection? scope = source;
      var requests = 0;
      final session = CompanionSession(
        repository,
        vault,
        scopeProvider: () => scope,
        requestFactory: () => ImmediateRequest((_) {
          requests++;
        }),
      );
      final row = await session.followUp(root, '等待期间跳章');
      await vault.ready.future;
      scope = null;
      vault.release.complete('fake');
      await until(() => !session.busy);
      expect(requests, 0);
      expect((await repository.byId(row.id))!.status, 'failed');
      expect((await repository.byId(row.id))!.error, contains('严格防剧透'));
      session.dispose();
    },
  );

  test('regenerating a follow-up reuses its question and parent but excludes its old answer', () async {
    final previous = await repository.create(
      source,
      profile,
      settings,
      replyTo: root.id,
      question: '原来的问题',
    );
    await repository.save(
      previous.update(content: '要保留的旧回答', status: 'complete'),
    );
    final vault = MemoryVault();
    await vault.write('one', 'fake');
    final sent = <List<Map<String, String>>>[];
    final session = CompanionSession(
      repository,
      vault,
      scopeProvider: () => source,
      requestFactory: () => ImmediateRequest(sent.add),
    );
    await session.explain(source, settings, parentId: previous.id);
    await until(() => !session.busy);
    final latest = session.current!;
    expect(latest.parentId, previous.id);
    expect(latest.replyTo, root.id);
    expect(latest.question, '原来的问题');
    expect(jsonEncode(sent.single), isNot(contains('要保留的旧回答')));
    expect((await repository.byId(previous.id))!.content, '要保留的旧回答');
    session.dispose();
  });

  test('schema 5 snapshot preserves old versions, API config, quotes and draft-free migration', () async {
    final revised = await repository.create(
      source,
      profile,
      settings,
      parentId: root.id,
    );
    await repository.save(revised.update(content: '旧版二', status: 'complete'));
    await store.saveQuote(source);
    await store.close();
    final path = '${temp.path}/reader.sqlite';
    final old = sqlite3.open(path);
    try {
      removeFutureFixtureTables(old, 5);
      old.execute('DROP INDEX IF EXISTS epub_image_offset');
      old.execute('DROP TABLE recall_fts');
      old.execute('DROP TABLE recall_chunks');
      old.execute('DROP TABLE recall_state');
      old.execute('DROP TABLE read_ranges');
      old.execute('DROP TABLE reading_extent');
      old.execute('DROP TABLE ai_drafts');
      old.execute('DROP INDEX ai_topic_history');
      for (final column in ['topic_id', 'reply_to', 'question', 'context']) {
        old.execute('ALTER TABLE ai_explanations DROP COLUMN $column');
      }
      old.execute('DROP TABLE reading_marks');
      old.execute('DROP TABLE reading_visits');
      old.execute('DROP TABLE rule_templates');
      old.execute('DROP TABLE chapter_undo');
      old.execute('DROP TABLE chapter_undo_meta');
      old.execute('PRAGMA user_version=5');
    } finally {
      old.close();
    }
    final backup = await snapshotBeforeUpgrade(path);
    expect(backup, isNotNull);
    final snapshot = sqlite3.open(backup!, mode: OpenMode.readOnly);
    try {
      expect(snapshot.select('PRAGMA user_version').single.values.single, 5);
      final columns = snapshot
          .select('PRAGMA table_info(ai_explanations)')
          .map((column) => column['name'])
          .toSet();
      expect(
        columns.intersection({'topic_id', 'reply_to', 'question', 'context'}),
        isEmpty,
      );
      expect(
        snapshot.select(
          "SELECT name FROM sqlite_master WHERE name IN ('removed_sources','removed_generated','ai_drafts') OR (type='trigger' AND name LIKE 'removed_%')",
        ),
        isEmpty,
      );
      expect(
        snapshot
            .select('SELECT content FROM ai_explanations ORDER BY id')
            .map((row) => row['content']),
        [root.content, '旧版二'],
      );
    } finally {
      snapshot.close();
    }
    store = ReaderStore(File(path));
    repository = AiRepository(store);
    expect((await repository.byId(root.id))!.topic, root.id);
    expect((await repository.byId(revised.id))!.topic, root.id);
    expect((await repository.byId(revised.id))!.content, '旧版二');
    expect((await repository.profiles()).single.model, 'test');
    expect((await store.quotes(book)).single.text, source.text);
    expect(await repository.draft(root.id), '');
  });
}
