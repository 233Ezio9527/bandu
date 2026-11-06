import 'dart:convert';

import 'package:bandu_reader/ai/chat_client.dart';
import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/ai/session.dart';
import 'package:bandu_reader/ai/task_routes.dart';
import 'package:bandu_reader/core/material_evidence.dart';
import 'package:bandu_reader/core/recall.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/core/text_filter_policy.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

import 'ai_repository_test.dart' show MemoryVault;

class _Request extends ChatRequest {
  _Request(this.capture);
  final void Function(ApiProfile, List<Map<String, String>>) capture;
  @override
  Stream<ChatEvent> stream(
    ApiProfile profile,
    String key,
    List<Map<String, String>> messages, {
    Uri? testEndpoint,
  }) async* {
    capture(profile, messages);
    yield const ChatEvent(text: '**银狐**还在桥边。', usage: 17, finish: 'stop');
  }
}

void main() {
  late ReaderStore store;
  late AiRepository repository;
  late CompanionSession session;
  late int book;
  late SourceSelection source, past;
  var allowed = true;
  final sent = <String>[];
  final models = <String>[];
  const settings = CompanionSettings(
    profileId: 'p',
    taskRoutes: {
      AiTask.wholeBookChat: AiTaskRoute(model: 'chat-model'),
      AiTask.followUp: AiTaskRoute(model: 'ordinary-follow-up'),
    },
  );
  setUp(() async {
    allowed = true;
    sent.clear();
    models.clear();
    store = ReaderStore.forTest(NativeDatabase.memory());
    book = await store.addBook('原创书籍', '/mock.txt');
    const text = '银狐在桥边。现在读到这里。未读结局必须保密。';
    await store.addBlocks(book, [const TextBlock(0, 0, text)]);
    past = await store.selection(book, 0, 6);
    source = await store.selection(book, 6, 13);
    repository = AiRepository(store);
    await repository.saveProfile(
      const ApiProfile(
        id: 'p',
        name: '离线',
        baseUrl: 'https://example.invalid',
        model: 'base',
        isDefault: true,
        retries: 0,
      ),
    );
    await repository.saveSettings(book, settings);
    session = CompanionSession(
      repository,
      MemoryVault()..values['p'] = 'not-a-real-key',
      scopeCheck: (s, _) async => allowed && s.bookId == book && s.end <= 13,
      recallSearch: (_, _, _, _) async => RecallResults(
        [past],
        materials: [MaterialEvidence.checked(77, past, '银狐曾在桥边。', const [])],
      ),
      requestFactory: () => _Request((p, m) {
        models.add(p.model);
        sent.add(jsonEncode(m));
      }),
    );
  });
  tearDown(() async {
    session.dispose();
    await store.close();
  });

  test('chat root, follow-up and regeneration use chat route, bounded evidence and preserved versions', () async {
    await session.chat(source, '银狐为什么等候？', settings);
    final root = session.current!;
    expect(root.wholeBookChat, true);
    expect(root.question, '银狐为什么等候？');
    expect(sent.single, contains('整书聊天'));
    expect(sent.single, contains('银狐曾在桥边'));
    expect(sent.single, isNot(contains('未读结局')));
    expect((await repository.byId(root.id))!.materials.single.outputId, 77);
    final next = await session.followUp(root, '再说说他的动机');
    for (var i = 0; i < 200 && session.busy; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(session.busy, false);
    expect(session.current!.id, next.id);
    expect(session.current!.wholeBookChat, true);
    await session.explain(source, settings, parentId: root.id);
    expect(session.current!.parentId, root.id);
    expect(session.current!.question, root.question);
    expect(models, everyElement('chat-model'));
    expect(
      (await store.usageTotals(
        filter: const AiUsageFilter(task: 'wholeBookChat'),
      )).attempts,
      3,
    );
    expect(await repository.history(book, wholeBookChat: true), hasLength(3));
    expect(await repository.history(book, wholeBookChat: false), isEmpty);
    expect((await repository.byId(root.id))!.content, root.content);
    expect(
      (await repository.provenanceFor((await repository.byId(next.id))!))
          .single
          .text,
      past.text,
    );
  });

  test('tightened scope and newly filtered inherited material block further chat without transport', () async {
    await session.chat(source, '银狐是谁？', settings);
    final root = session.current!;
    allowed = false;
    await expectLater(session.followUp(root, '继续'), throwsStateError);
    expect(sent, hasLength(1));
    allowed = true;
    await store.saveTextFilters(book, [const TextFilterRule('银狐')]);
    await expectLater(session.followUp(root, '继续'), throwsStateError);
    expect(sent, hasLength(1));
    expect((await repository.byId(root.id))!.content, root.content);
  });
}
