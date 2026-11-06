import 'dart:convert';

import 'package:bandu_reader/ai/chat_client.dart';
import 'package:bandu_reader/ai/chapter_assistant.dart';
import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/ai/session.dart';
import 'package:bandu_reader/ai/templates.dart';
import 'package:bandu_reader/ai/work_coordinator.dart';
import 'package:bandu_reader/analysis/controller.dart';
import 'package:bandu_reader/core/epub_source.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/ideas/repository.dart';
import 'package:bandu_reader/ideas/session.dart';
import 'package:bandu_reader/reports/controller.dart';
import 'package:crypto/crypto.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

import 'ai_repository_test.dart' show MemoryVault;
import 'conversation_test.dart' show until;

typedef _Call = ({
  ApiProfile profile,
  String key,
  List<Map<String, String>> messages,
});

class _Request extends ChatRequest {
  _Request(
    this.calls,
    this.reply, {
    this.failPrimary,
    this.partial = '',
    this.onFailure,
  });
  final List<_Call> calls;
  final String Function() reply;
  final bool Function()? failPrimary;
  final void Function()? onFailure;
  final String partial;
  @override
  Stream<ChatEvent> stream(
    ApiProfile profile,
    String key,
    List<Map<String, String>> messages, {
    Uri? testEndpoint,
  }) async* {
    yield const ChatEvent();
    if (beforeDispatch != null) await beforeDispatch!();
    if (cancelled) return;
    calls.add((profile: profile, key: key, messages: messages));
    if (profile.id == 'p' && (failPrimary?.call() ?? true)) {
      if (partial.isNotEmpty) yield ChatEvent(text: partial);
      onFailure?.call();
      throw const ChatFailure('temporary', retryable: true);
    }
    yield ChatEvent(text: reply());
    yield const ChatEvent(finish: 'stop', usage: 12);
  }
}

void main() {
  late ReaderStore store;
  late AiRepository ai;
  late MemoryVault vault;
  late int book;
  late List<_Call> calls;
  const settings = CompanionSettings(profileId: 'p', fallbackProfileId: 'b'),
      text = '第一章\n银狐在桥边等待旅人。';
  const material = '{"summary":"银狐在桥边等候。","facts":[]}';
  final report = jsonEncode({
    'brief': '银狐的动机仍需验证。',
    'sections': [
      {
        'heading': '人物动机',
        'body': '资料不足，不能确定。',
        'refs': [1],
        'inferred': true,
      },
    ],
  });
  setUp(() async {
    store = ReaderStore.forTest(NativeDatabase.memory());
    ai = AiRepository(store);
    calls = [];
    book = await store.addBook('原创样本', '/mock.txt');
    await store.addBlocks(book, [const TextBlock(0, 0, text)]);
    await store.addChapters(book, [ChapterEntry('第一章', '', 0, text.length)]);
    await store.setState(book, 'ready');
    await ai.saveProfile(
      const ApiProfile(
        id: 'p',
        name: '主接口',
        baseUrl: 'https://primary.invalid',
        model: 'primary',
        maxTokens: 8192,
        retries: 0,
        isDefault: true,
      ),
    );
    await ai.saveProfile(
      const ApiProfile(
        id: 'b',
        name: '备用接口',
        baseUrl: 'https://backup.invalid',
        model: 'backup',
        maxTokens: 8192,
        retries: 0,
      ),
    );
    await ai.saveSettings(book, settings);
    vault = MemoryVault()
      ..values.addAll({'p': 'synthetic-primary', 'b': 'synthetic-backup'});
  });
  tearDown(() => store.close());
  AnalysisController analysis() => AnalysisController(
    ai,
    vault,
    coordinator: AiWorkCoordinator(),
    requestFactory: () => _Request(calls, () => material),
  );
  Future<int> parse(AnalysisController controller) async {
    final id = await controller.prepare(
      await controller.estimate(book),
      mode: 'full',
    );
    await controller.start(id);
    return id;
  }

  test('explanations, regenerated versions, follow-up and book chat retain the actual backup profile', () async {
    final session = CompanionSession(
      ai,
      vault,
      scopeCheck: (_, _) async => true,
      requestFactory: () => _Request(
        calls,
        () => '备用回答${calls.where((c) => c.profile.id == 'b').length}',
      ),
    );
    addTearDown(session.dispose);
    final source = await store.selection(book, 0, text.length);
    await session.explain(source, settings);
    final first = session.current!;
    expect(first.status, 'complete');
    expect(first.profile.id, 'b');
    await session.explain(source, settings, parentId: first.id);
    final regenerated = session.current!;
    expect(regenerated.parentId, first.id);
    expect(regenerated.profile.id, 'b');
    expect((await ai.byId(first.id))!.content, '备用回答1');
    expect((await ai.byId(regenerated.id))!.content, '备用回答2');
    await session.followUp(first, '为什么这样做？');
    await until(() => !session.busy);
    expect(session.current!.replyTo, first.id);
    expect(session.current!.profile.id, 'b');
    await session.chat(source, '聊聊这个人物。', settings);
    expect(session.current!.wholeBookChat, true);
    expect(session.current!.profile.id, 'b');
    expect(calls.map((c) => c.profile.id).toList(), [
      'p',
      'b',
      'p',
      'b',
      'p',
      'b',
      'p',
      'b',
    ]);
    expect(
      calls
          .where((c) => c.profile.id == 'b')
          .every((c) => c.key == 'synthetic-backup'),
      true,
    );
  });
  test(
    'partial primary answers remain separate after manual regeneration',
    () async {
      var failing = true;
      final session = CompanionSession(
        ai,
        vault,
        scopeCheck: (_, _) async => true,
        requestFactory: () => _Request(
          calls,
          () => '主接口恢复',
          partial: '保留半段解释',
          failPrimary: () => failing,
        ),
      );
      addTearDown(session.dispose);
      final source = await store.selection(book, 0, text.length);
      await session.explain(source, settings);
      final old = session.current!;
      expect(old.status, 'failed');
      expect(old.profile.id, 'p');
      expect(old.content, '保留半段解释');
      expect(calls.length, 1);
      failing = false;
      await session.explain(source, settings, parentId: old.id);
      expect(session.current!.content, '主接口恢复');
      expect(session.current!.profile.id, 'p');
      expect((await ai.byId(old.id))!.content, '保留半段解释');
      expect((await ai.byId(old.id))!.status, 'failed');
    },
  );
  test('scope shrink after primary failure prevents a backup dispatch and attempt row', () async {
    var allowed = true;
    final session = CompanionSession(
      ai,
      vault,
      scopeCheck: (_, _) async => allowed,
      requestFactory: () =>
          _Request(calls, () => '不应生成', onFailure: () => allowed = false),
    );
    addTearDown(session.dispose);
    await session.explain(
      await store.selection(book, 0, text.length),
      settings,
    );
    expect(calls.map((c) => c.profile.id).toList(), ['p']);
    expect((await store.usageTotals()).attempts, 1);
    expect(session.current!.status, 'failed');
    expect(session.current!.content, isEmpty);
  });
  test('analysis cache identity follows the answering model rather than the failed primary', () async {
    final controller = analysis();
    addTearDown(controller.dispose);
    await parse(controller);
    final output = await store
        .customSelect('SELECT * FROM analysis_outputs ORDER BY id DESC LIMIT 1')
        .getSingle();
    expect(output.read<String>('status'), 'complete');
    final actual = calls.last.profile;
    expect(actual.id, 'b');
    expect(actual.maxTokens, 2048);
    final expected = sha256
        .convert(
          utf8.encode(
            jsonEncode({
              'messages': calls.last.messages,
              'profile': actual.requestIdentity(),
            }),
          ),
        )
        .toString();
    expect(output.read<String>('input_hash'), expected);
    expect(jsonDecode(output.read<String>('profile_json'))['id'], 'b');
    await parse(controller);
    expect(calls.length, 4);
    await ai.saveSettings(book, const CompanionSettings(profileId: 'b'));
    await parse(controller);
    expect(calls.length, 4);
    final reused = await store
        .customSelect(
          'SELECT reused_from,profile_json FROM analysis_outputs ORDER BY id DESC LIMIT 1',
        )
        .getSingle();
    expect(reused.readNullable<int>('reused_from'), isNotNull);
    expect(jsonDecode(reused.read<String>('profile_json'))['id'], 'b');
  });
  test('report versions store actual backup configuration and respect the report output ceiling', () async {
    final parsed = analysis();
    addTearDown(parsed.dispose);
    await parse(parsed);
    calls.clear();
    final controller = ReportController(
      ai,
      vault,
      coordinator: AiWorkCoordinator(),
      canUse: (_, _) async => true,
      requestFactory: () => _Request(calls, () => report),
    );
    addTearDown(controller.dispose);
    final id = await controller.prepare(book);
    await controller.start(id);
    expect((await store.report(id))!.status, 'complete');
    final version = await store
        .customSelect(
          'SELECT profile_json FROM report_versions ORDER BY id DESC LIMIT 1',
        )
        .getSingle();
    final profile = jsonDecode(version.read<String>('profile_json'));
    expect(profile['id'], 'b');
    expect(profile['model'], 'backup');
    expect(profile['maxTokens'], 4096);
    expect(calls.map((c) => c.profile.id).toList(), ['p', 'b']);
  });
  for (final summary in [false, true]) {
    test(
      'idea ${summary ? 'summary' : 'discussion'} keeps its original text and actual answering model',
      () async {
        final ideas = IdeaRepository(store),
            note = await IdeaRepository(store).add(book, '我猜银狐在等朋友。', []);
        final session = IdeaSession(
          ideas,
          ai,
          vault,
          checkSource: (_, _) async {},
          scopeRevision: () => 0,
          available: () => true,
          requestFactory: () => _Request(calls, () => '备用讨论，仍然是猜测。'),
        );
        addTearDown(session.dispose);
        if (summary) {
          await session.summarize(book, [note.id]);
        } else {
          await session.discuss(note);
        }
        expect(session.status, 'complete');
        expect(session.current!.model, 'backup');
        expect((await ideas.run(session.current!.id))!.model, 'backup');
        expect((await ideas.byId(note.id))!.body, note.body);
        expect(calls.map((c) => c.profile.id).toList(), ['p', 'b']);
        expect(await store.readRanges(book, 0, text.length), isEmpty);
      },
    );
  }
  test('chapter assistance uses the task cap on the backup and never applies its suggestion', () async {
    final assistant = ChapterPatternAssistant(
      ai,
      vault,
      requestFactory: () =>
          _Request(calls, () => jsonEncode({'pattern': r'^第[一二]章$'})),
    );
    addTearDown(assistant.cancel);
    final pattern = await assistant.suggest(book, [
      '第一章',
      '第二章',
    ], permitted: () => true);
    expect(pattern, r'^第[一二]章$');
    expect(calls.last.profile.maxTokens, 1024);
    expect((await store.chapters(book)).single.title, '第一章');
  });
  test('preference templates do not change a destination backup or copy one into a template', () async {
    final templates = CompanionTemplateRepository(ai);
    await templates.save('偏好模板', settings);
    expect((await templates.list()).values.single.fallbackProfileId, isNull);
    final other = await store.addBook('另一本', '/other.txt');
    await ai.saveSettings(
      other,
      const CompanionSettings(profileId: 'b', fallbackProfileId: 'p'),
    );
    await templates.copyTo([other], settings);
    expect((await ai.settings(other)).profileId, 'b');
    expect((await ai.settings(other)).fallbackProfileId, 'p');
    expect((await store.usageTotals()).attempts, 0);
  });
}
