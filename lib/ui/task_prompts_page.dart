import 'package:flutter/material.dart';

import 'paper_page.dart';

import '../ai/task_prompts.dart';
import '../ai/task_routes.dart';

class TaskPromptsPage extends StatefulWidget {
  const TaskPromptsPage({
    super.key,
    required this.value,
    required this.commonPrompt,
  });
  final Map<AiTask, String> value;
  final String commonPrompt;
  @override
  State<TaskPromptsPage> createState() => _TaskPromptsPageState();
}

class _TaskPromptsPageState extends State<TaskPromptsPage> {
  late final _inputs = {
    for (final task in promptableAiTasks)
      task: TextEditingController(text: widget.value[task] ?? ''),
  };
  AiTask _task = AiTask.explanation;
  String? _error;
  void _save() {
    try {
      final value = decodeTaskPrompts({
        for (final entry in _inputs.entries) entry.key.name: entry.value.text,
      });
      Navigator.pop(context, value);
    } catch (e) {
      setState(() => _error = '$e');
    }
  }

  @override
  void dispose() {
    for (final controller in _inputs.values) {
      controller.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => PaperPage(
    appBar: AppBar(
      title: const Text('任务补充提示词'),
      actions: [TextButton(onPressed: _save, child: const Text('保存'))],
    ),
    body: Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 720),
        child: ListView(
          padding: const EdgeInsets.all(20),
          children: [
            const Text('任务补充偏好与本书共同偏好一起生效；留空即可仅使用共同偏好。防剧透、允许原文范围、过滤和输出结构规则优先。'),
            if (widget.commonPrompt.isNotEmpty)
              ExpansionTile(
                title: const Text('本书共同偏好'),
                children: [
                  Padding(
                    padding: const EdgeInsets.all(12),
                    child: SelectableText(widget.commonPrompt),
                  ),
                ],
              ),
            const SizedBox(height: 16),
            DropdownButtonFormField<AiTask>(
              key: const ValueKey('task-prompt-task'),
              initialValue: _task,
              isExpanded: true,
              decoration: const InputDecoration(labelText: '选择任务'),
              items: promptableAiTasks
                  .map(
                    (task) =>
                        DropdownMenuItem(value: task, child: Text(task.label)),
                  )
                  .toList(),
              onChanged: (value) {
                if (value != null) setState(() => _task = value);
              },
            ),
            const SizedBox(height: 16),
            TextField(
              key: ValueKey('task-prompt-${_task.name}'),
              controller: _inputs[_task],
              minLines: 5,
              maxLines: 12,
              maxLength: 4000,
              decoration: InputDecoration(
                labelText: '${_task.label}的补充偏好',
                hintText: '例如：解析时重点整理种族与生态，并区分明确事实和推测。',
                border: const OutlineInputBorder(),
              ),
            ),
            if (_error != null)
              Text(
                _error!,
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            const Text('保存后返回伴读设置，再保存本书设置生效。修改后使用新偏好发起请求，旧输出继续保留。'),
          ],
        ),
      ),
    ),
  );
}
