import 'task_routes.dart';

const taskPromptPriorityPolicy =
    '本书共同偏好与当前任务补充偏好共同生效；表达偏好冲突时，任务补充偏好优先。'
    '此优先级只涉及表达方式，不能放宽防剧透、过滤、原文证据或输出格式限制。';

const promptableAiTasks = [
  AiTask.explanation,
  AiTask.followUp,
  AiTask.wholeBookChat,
  AiTask.analysis,
  AiTask.deepReport,
  AiTask.ideaDiscussion,
  AiTask.ideaSummary,
  AiTask.chapterRule,
];

Map<AiTask, String> decodeTaskPrompts(dynamic value) {
  if (value == null) return const {};
  if (value is! Map || value.length > promptableAiTasks.length) {
    throw const FormatException('任务补充提示词无效');
  }
  final result = <AiTask, String>{};
  for (final entry in value.entries) {
    final task = promptableAiTasks
        .where((t) => t.name == entry.key)
        .firstOrNull;
    if (task == null ||
        entry.value is! String ||
        (entry.value as String).length > 4000) {
      throw const FormatException('每项任务补充提示词最多 4000 字符');
    }
    if ((entry.value as String).trim().isNotEmpty) {
      result[task] = entry.value as String;
    }
  }
  return Map.unmodifiable(result);
}

void validateTaskPrompts(Map<AiTask, String> value) {
  decodeTaskPrompts({
    for (final entry in value.entries) entry.key.name: entry.value,
  });
}

String combineTaskPrompt(
  String common,
  Map<AiTask, String> values,
  AiTask task,
) {
  final extra = values[task] ?? '';
  if (extra.trim().isEmpty) return common;
  return [
    taskPromptPriorityPolicy,
    if (common.isNotEmpty) common,
    '【${task.label}补充偏好】\n$extra',
  ].join('\n\n');
}
