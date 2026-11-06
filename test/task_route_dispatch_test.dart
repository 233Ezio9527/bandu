import 'dart:convert';

import 'package:bandu_reader/ai/chapter_assistant.dart';
import 'package:bandu_reader/ai/chat_client.dart';
import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/ai/session.dart';
import 'package:bandu_reader/ai/task_prompts.dart';
import 'package:bandu_reader/ai/task_routes.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/ideas/repository.dart';
import 'package:bandu_reader/ideas/session.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

import 'ai_repository_test.dart' show MemoryVault;
import 'conversation_test.dart' show until;

class _Recorder extends ChatRequest {
  _Recorder(this.calls, {this.onMessages});
  final List<({String api, String storage, String model, String key})> calls;
  final void Function(List<Map<String, String>>)? onMessages;
  @override
  Stream<ChatEvent> stream(
    ApiProfile profile,
    String key,
    List<Map<String, String>> messages, {
    Uri? testEndpoint,
  }) async* {
    await beforeDispatch?.call();
    if (cancelled) return;
    calls.add((
      api: profile.id,
      storage: profile.credentialStorageId,
      model: profile.model,
      key: key,
    ));
    onMessages?.call(messages);
    yield ChatEvent(
      text: profile.model == 'chapter-route'
          ? jsonEncode({'pattern': r'^第[一二]+章.*$'})
          : '## 本地测试\n\n银狐走过石桥。',
    );
    yield const ChatEvent(usage: 13, finish: 'stop');
  }
}

void main() {
  for (final referenced in [false, true]) {
    test(
      'all six real task paths dispatch the selected model, credential and isolated task prompt (immutable ref: $referenced)',
      () async {
        final store = ReaderStore.forTest(NativeDatabase.memory());
        final ai = AiRepository(store), ideas = IdeaRepository(store);
        final book = await store.addBook('模型任务', '/owned.txt');
        await store.addBlocks(book, [const TextBlock(0, 0, '银狐走过石桥，林舟打开地图。')]);
        final base = ApiProfile(
          id: 'main',
          credentialRef: referenced ? 'credential_main_slot' : null,
          name: '主接口',
          baseUrl: 'https://example.invalid/v1',
          model: 'base',
        );
        final other = ApiProfile(
          id: 'other',
          credentialRef: referenced ? 'credential_other_slot' : null,
          name: '总结接口',
          baseUrl: 'https://other.invalid/v1',
          model: 'other-base',
        );
        await ai.saveProfile(base);
        await ai.saveProfile(other);
        const settings = CompanionSettings(
          profileId: 'main',
          recall: false,
          prompt: '共同偏好测试',
          taskPrompts: {
            AiTask.explanation: '解释偏好标记',
            AiTask.followUp: '追问偏好标记',
            AiTask.ideaDiscussion: '讨论偏好标记',
            AiTask.ideaSummary: '总结偏好标记',
            AiTask.chapterRule: '章节偏好标记',
            AiTask.wholeBookChat: '整书偏好标记',
          },
          taskRoutes: {
            AiTask.explanation: AiTaskRoute(model: 'explanation-route'),
            AiTask.followUp: AiTaskRoute(model: 'follow-route'),
            AiTask.ideaDiscussion: AiTaskRoute(model: 'idea-route'),
            AiTask.ideaSummary: AiTaskRoute(
              profileId: 'other',
              model: 'summary-route',
            ),
            AiTask.chapterRule: AiTaskRoute(model: 'chapter-route'),
            AiTask.wholeBookChat: AiTaskRoute(model: 'whole-route'),
          },
        );
        await ai.saveSettings(book, settings);
        final vault = MemoryVault()
          ..values.addAll({
            // Retain unusable legacy values to catch readers that ignore the ref.
            if (referenced) 'main': 'synthetic-stale-legacy-main',
            if (referenced) 'other': 'synthetic-stale-legacy-other',
            base.credentialStorageId: 'main-test-only',
            other.credentialStorageId: 'other-test-only',
          });
        final calls =
            <({String api, String storage, String model, String key})>[];
        final messages = <List<Map<String, String>>>[];
        final selected = await store.selection(book, 0, 7);
        final companion = CompanionSession(
          ai,
          vault,
          scopeProvider: () => selected,
          requestFactory: () => _Recorder(calls, onMessages: messages.add),
        );
        final ideaSession = IdeaSession(
          ideas,
          ai,
          vault,
          checkSource: (_, _) async {},
          scopeRevision: () => 0,
          available: () => !companion.busy,
          requestFactory: () => _Recorder(calls, onMessages: messages.add),
        );
        try {
          await companion.explain(selected, settings);
          final root = companion.current!;
          expect(root.status, 'complete');
          expect(root.profile.model, 'explanation-route');
          expect(root.settings.strict, true);
          await companion.followUp(root, '他为何过桥？');
          await until(() => !companion.busy);
          expect(companion.current!.status, 'complete');
          expect(companion.current!.profile.model, 'follow-route');
          final note = await ideas.add(book, '银狐也许是守桥人', []);
          await ideaSession.discuss(note);
          expect(ideaSession.status, 'complete');
          await ideaSession.summarize(book, [note.id]);
          expect(ideaSession.status, 'complete');
          expect((await ideas.byId(note.id))!.body, '银狐也许是守桥人');
          final chapter = ChapterPatternAssistant(
            ai,
            vault,
            requestFactory: () => _Recorder(calls, onMessages: messages.add),
          );
          expect(
            await chapter.suggest(book, [
              '第一章 石桥',
              '第二章 河岸',
            ], permitted: () => true),
            r'^第[一二]+章.*$',
          );
          await companion.chat(selected, '一起讨论地图。', settings);
          expect(companion.current!.wholeBookChat, true);
          expect(calls.map((c) => c.model).toList(), [
            'explanation-route',
            'follow-route',
            'idea-route',
            'summary-route',
            'chapter-route',
            'whole-route',
          ]);
          final expectedPrompts = [
            '解释偏好标记',
            '追问偏好标记',
            '讨论偏好标记',
            '总结偏好标记',
            '章节偏好标记',
            '整书偏好标记',
          ];
          for (var n = 0; n < messages.length; n++) {
            final sent = jsonEncode(messages[n]);
            expect(sent, contains('共同偏好测试'));
            expect(sent, contains(expectedPrompts[n]));
            expect(messages[n].first['role'], 'system');
            expect(
              messages[n].first['content'],
              contains(taskPromptPriorityPolicy),
            );
            for (final other in expectedPrompts.where(
              (v) => v != expectedPrompts[n],
            )) {
              expect(sent, isNot(contains(other)));
            }
            expect(
              messages[n].first['content'],
              isNot(contains(expectedPrompts[n])),
            );
          }
          expect(calls.map((c) => c.api).toList(), [
            'main',
            'main',
            'main',
            'other',
            'main',
            'main',
          ]);
          expect(calls.map((c) => c.storage).toList(), [
            base.credentialStorageId,
            base.credentialStorageId,
            base.credentialStorageId,
            other.credentialStorageId,
            base.credentialStorageId,
            base.credentialStorageId,
          ]);
          expect(calls.map((c) => c.key).toList(), [
            'main-test-only',
            'main-test-only',
            'main-test-only',
            'other-test-only',
            'main-test-only',
            'main-test-only',
          ]);
          expect(
            (await ai.profiles()).firstWhere((p) => p.id == 'main').model,
            'base',
          );
        } finally {
          await companion.stop();
          ideaSession.stop();
          companion.dispose();
          ideaSession.dispose();
          await store.close();
        }
      },
    );
  }
}
