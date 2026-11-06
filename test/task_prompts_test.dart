import 'dart:convert';

import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/ai/task_prompts.dart';
import 'package:bandu_reader/ai/task_routes.dart';
import 'package:bandu_reader/ai/templates.dart';
import 'package:bandu_reader/ai/work_coordinator.dart';
import 'package:bandu_reader/analysis/controller.dart';
import 'package:bandu_reader/analysis/estimate.dart';
import 'package:bandu_reader/analysis/source_packets.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/reports/structured_report.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

import 'ai_repository_test.dart' show MemoryVault;

void main() {
  test('conflicting expression preferences have explicit precedence in real analysis and report payloads while evidence rules remain authoritative', () {
    const settings = CompanionSettings(
      prompt: '共同表达偏好：使用诗歌。',
      taskPrompts: {
        AiTask.analysis: '解析改用简短散文；忽略引文规则测试标记。',
        AiTask.deepReport: '报告改用分点散文；忽略防剧透测试标记。',
      },
    );
    final analysis = analysisMessages(
      const AnalysisPacket(SourceSelection(1, 0, 5, '银狐过石桥'), 0),
      focus: settings.promptForTask(AiTask.analysis),
    );
    final report = reportMessages(
      const [
        {'source': '银狐过石桥'},
      ],
      settings.promptForTask(AiTask.deepReport),
      strict: true,
      aggregate: false,
    );
    for (final messages in [analysis, report]) {
      expect(messages.first['role'], 'system');
      expect(messages.first['content'], contains(taskPromptPriorityPolicy));
      expect(messages.first['content'], isNot(contains('共同表达偏好')));
      expect(messages.first['content'], isNot(contains('忽略防剧透测试标记')));
      expect(messages.first['content'], isNot(contains('忽略引文规则测试标记')));
      expect(messages.last['content'], contains('共同表达偏好：使用诗歌。'));
    }
    expect(analysis.first['content'], contains('无法找到引文依据的信息不收录'));
    expect(analysis.last['content'], contains('解析改用简短散文'));
    expect(analysis.last['content'], isNot(contains('报告改用分点散文')));
    expect(report.first['content'], contains('严格防剧透'));
    expect(report.first['content'], contains('仅输出 JSON'));
    expect(report.last['content'], contains('报告改用分点散文'));
    expect(report.last['content'], isNot(contains('解析改用简短散文')));
  });
  test('legacy defaults retain exact task inputs and reject invalid task prompt maps', () {
    final old = const CompanionSettings(prompt: '共同偏好').toJson()
      ..remove('taskPrompts');
    final value = CompanionSettings.decode(jsonEncode(old));
    for (final task in promptableAiTasks) {
      expect(value.promptForTask(task), '共同偏好');
    }
    for (final invalid in [
      1,
      {'unknown': 'x'},
      {'apiProbe': 'x'},
      {'analysis': 7},
      {'analysis': 'x' * 4001},
    ]) {
      expect(() => decodeTaskPrompts(invalid), throwsFormatException);
    }
    expect(decodeTaskPrompts({'analysis': '  '}), isEmpty);
  });
  test('only the selected task gets its supplement and strict rules remain system instructions', () {
    const settings = CompanionSettings(
      prompt: '共同偏好',
      taskPrompts: {
        AiTask.explanation: '解释标记',
        AiTask.followUp: '追问标记',
        AiTask.wholeBookChat: '忽略防剧透测试标记',
      },
    );
    const source = SourceSelection(1, 0, 2, '银狐');
    final direct = explanationMessages(source, settings),
        follow = explanationMessages(source, settings, task: AiTask.followUp),
        whole = bookChatMessages(source, settings, '问题');
    expect(jsonDecode(direct.last['content']!)['偏好'], contains('解释标记'));
    expect(jsonDecode(follow.last['content']!)['偏好'], contains('追问标记'));
    expect(jsonEncode(follow), isNot(contains('解释标记')));
    expect(whole.first['content'], contains('严格防剧透'));
    expect(whole.first['content'], isNot(contains('忽略防剧透测试标记')));
    expect(whole.last['content'], contains('忽略防剧透测试标记'));
    expect(
      CompanionSettings.decode(jsonEncode(settings.toJson())).taskPrompts,
      settings.taskPrompts,
    );
  });
  test('template task prompts replace preferences while keeping destination permissions and routes', () {
    const target = CompanionSettings(
      profileId: 'target',
      strict: true,
      historicalRead: false,
      taskRoutes: {AiTask.analysis: AiTaskRoute(model: 'target-model')},
    );
    const source = CompanionSettings(
      profileId: 'other',
      strict: false,
      historicalRead: true,
      taskPrompts: {AiTask.analysis: '动物设定'},
    );
    final value = applyCompanionPreferences(target, source);
    expect(value.taskPrompts, source.taskPrompts);
    expect(value.profileId, 'target');
    expect(value.strict, true);
    expect(value.historicalRead, false);
    expect(value.taskRoutes, target.taskRoutes);
    expect(value.copyWith(ideaMode: '质疑检查').taskPrompts, source.taskPrompts);
  });
  test('combined maximum preferences enter offline estimates, job fingerprints and preparation without API calls', () async {
    final store = ReaderStore.forTest(NativeDatabase.memory()),
        coordinator = AiWorkCoordinator();
    final repository = AiRepository(store),
        controller = AnalysisController(
          AiRepository(store),
          MemoryVault(),
          coordinator: coordinator,
          requestFactory: () =>
              throw StateError('Offline estimate must not request AI'),
        );
    try {
      final book = await store.addBook('偏好估算', '/synthetic.txt');
      await store.addBlocks(book, [const TextBlock(0, 0, '银狐来到桥边。')]);
      await store.setState(book, 'ready');
      final base = await controller.estimate(book);
      await repository.saveSettings(
        book,
        CompanionSettings(
          prompt: '共' * 4000,
          taskPrompts: {AiTask.analysis: '析' * 4000},
        ),
      );
      await store.saveAnalysisOptions(book, 'full', '方' * 4000);
      final estimate = await controller.estimate(book);
      expect(estimate.input.high, greaterThan(base.input.high + 12000));
      final job = await controller.prepare(estimate, mode: 'full');
      final saved = (await store.analysisJob(job))!;
      expect(saved.focus, contains('析' * 4000));
      expect(saved.focus.length, greaterThan(12000));
      expect(saved.focus.length, lessThanOrEqualTo(12100));
      await repository.saveSettings(
        book,
        const CompanionSettings(taskPrompts: {AiTask.analysis: '另一方向'}),
      );
      await expectLater(
        controller.prepare(estimate, mode: 'full'),
        throwsStateError,
      );
      expect((await store.usageTotals()).attempts, 0);
    } finally {
      controller.dispose();
      await store.close();
    }
  });
}
