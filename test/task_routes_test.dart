import 'dart:convert';

import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/ai/task_routes.dart';
import 'package:bandu_reader/ai/templates.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late ReaderStore store;
  late AiRepository ai;
  late int book;
  const main = ApiProfile(
    id: 'main',
    name: '主接口',
    baseUrl: 'https://example.com/v1',
    model: 'base',
    timeoutSeconds: 123,
    retries: 1,
    maxTokens: 4096,
    isDefault: true,
    requestUsage: true,
  );
  const other = ApiProfile(
    id: 'other',
    name: '另一个',
    baseUrl: 'https://other.invalid/v1',
    model: 'other-base',
  );
  setUp(() async {
    store = ReaderStore.forTest(NativeDatabase.memory());
    ai = AiRepository(store);
    book = await store.addBook('模型路由', '/synthetic.txt');
    await ai.saveProfile(main);
    await ai.saveProfile(other);
  });
  tearDown(() => store.close());

  test('every unset task inherits book API; model override reuses credential identity and limits', () async {
    const settings = CompanionSettings(
      profileId: 'main',
      taskRoutes: {AiTask.followUp: AiTaskRoute(model: ' follow-model ')},
    );
    for (final task in AiTask.values) {
      final route = await ai.profileForTask(settings, task);
      expect(route.id, main.id);
      expect(route.endpoint, main.endpoint);
      expect(route.timeoutSeconds, 123);
      expect(route.maxTokens, 4096);
      expect(route.retries, 1);
      expect(route.requestUsage, true);
      expect(route.model, task == AiTask.followUp ? 'follow-model' : 'base');
    }
    expect(
      (await ai.profiles()).singleWhere((p) => p.id == 'main').model,
      'base',
    );
  });
  test(
    'task selects separate API and model, survives JSON and book persistence',
    () async {
      const settings = CompanionSettings(
        profileId: 'main',
        strict: true,
        taskRoutes: {
          AiTask.ideaSummary: AiTaskRoute(profileId: 'other', model: 'summary'),
        },
      );
      await ai.saveSettings(book, settings);
      final saved = await ai.settings(book);
      final profile = await ai.profileForTask(saved, AiTask.ideaSummary);
      expect(profile.id, 'other');
      expect(profile.model, 'summary');
      expect(profile.endpoint, other.endpoint);
      expect(saved.strict, true);
      expect(saved.taskRoutes, settings.taskRoutes);
      expect(saved.copyWith(recall: false).taskRoutes, settings.taskRoutes);
      final json = settings.toJson()..remove('taskRoutes');
      expect(CompanionSettings.decode(jsonEncode(json)).taskRoutes, isEmpty);
    },
  );
  test(
    'deleted explicit API never silently switches to valid main default',
    () async {
      const settings = CompanionSettings(
        profileId: 'main',
        taskRoutes: {AiTask.chapterRule: AiTaskRoute(profileId: 'other')},
      );
      await ai.deleteProfile('other');
      await expectLater(
        ai.profileForTask(settings, AiTask.chapterRule),
        throwsA(isA<StateError>()),
      );
      expect(
        (await ai.profileForTask(settings, AiTask.explanation)).id,
        'main',
      );
    },
  );
  test(
    'task can select existing API before the main API is assigned',
    () async {
      const settings = CompanionSettings(
        taskRoutes: {AiTask.ideaDiscussion: AiTaskRoute(profileId: 'other')},
      );
      expect(
        (await ai.profileForTask(settings, AiTask.ideaDiscussion)).id,
        'other',
      );
      await expectLater(
        ai.profileForTask(settings, AiTask.explanation),
        throwsStateError,
      );
    },
  );
  test('preference templates preserve destination task assignments and spoiler scope', () {
    const target = CompanionSettings(
      profileId: 'main',
      taskRoutes: {AiTask.followUp: AiTaskRoute(model: 'target')},
    );
    const source = CompanionSettings(
      profileId: 'other',
      strict: false,
      prompt: '朋友式',
      taskRoutes: {
        AiTask.followUp: AiTaskRoute(profileId: 'other', model: 'source'),
      },
    );
    final applied = applyCompanionPreferences(target, source);
    expect(applied.prompt, '朋友式');
    expect(applied.strict, true);
    expect(applied.profileId, 'main');
    expect(applied.taskRoutes, target.taskRoutes);
  });
  test('idea summary inherits analysis per field and explicit API overrides inheritance', () async {
    const routes = {
      AiTask.analysis: AiTaskRoute(profileId: 'other', model: 'analysis-model'),
    };
    final inherited = await ai.profileForTask(
      const CompanionSettings(profileId: 'main', taskRoutes: routes),
      AiTask.ideaSummary,
    );
    expect(inherited.id, 'other');
    expect(inherited.model, 'analysis-model');
    final modelOnly = await ai.profileForTask(
      const CompanionSettings(
        profileId: 'main',
        taskRoutes: {
          ...routes,
          AiTask.ideaSummary: AiTaskRoute(model: 'summary-model'),
        },
      ),
      AiTask.ideaSummary,
    );
    expect(modelOnly.id, 'other');
    expect(modelOnly.model, 'summary-model');
    final explicit = await ai.profileForTask(
      const CompanionSettings(
        profileId: 'main',
        taskRoutes: {
          ...routes,
          AiTask.ideaSummary: AiTaskRoute(profileId: 'main'),
        },
      ),
      AiTask.ideaSummary,
    );
    expect(explicit.id, 'main');
    expect(explicit.model, 'base');
    final discussion = await ai.profileForTask(
      const CompanionSettings(
        profileId: 'main',
        taskRoutes: {
          AiTask.wholeBookChat: AiTaskRoute(
            profileId: 'other',
            model: 'chat-model',
          ),
        },
      ),
      AiTask.ideaDiscussion,
    );
    expect(discussion.id, 'other');
    expect(discussion.model, 'chat-model');
  });
  test(
    'bad route data rejected and empty inherited routes normalize away',
    () async {
      expect(
        decodeTaskRoutes({
          'explanation': {'model': '  '},
        }),
        isEmpty,
      );
      for (final data in [
        [],
        {'unknown': {}},
        {
          'explanation': {'model': 5},
        },
        {
          'explanation': {'model': 'bad\nmodel'},
        },
        {
          'explanation': {'profileId': '../key'},
        },
      ]) {
        expect(() => decodeTaskRoutes(data), throwsA(anything));
      }
      await expectLater(
        ai.saveSettings(
          book,
          const CompanionSettings(
            taskRoutes: {AiTask.explanation: AiTaskRoute(model: 'bad\nmodel')},
          ),
        ),
        throwsFormatException,
      );
      expect((await ai.settings(book)).taskRoutes, isEmpty);
    },
  );
}
