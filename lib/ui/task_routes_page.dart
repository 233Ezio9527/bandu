import 'package:flutter/material.dart';

import 'paper_page.dart';

import '../ai/models.dart';
import '../ai/task_routes.dart';

const configurableAiTasks = [
  AiTask.explanation,
  AiTask.followUp,
  AiTask.ideaDiscussion,
  AiTask.ideaSummary,
  AiTask.chapterRule,
  AiTask.analysis,
  AiTask.wholeBookChat,
  AiTask.deepReport,
];

class TaskRoutesPage extends StatefulWidget {
  const TaskRoutesPage({
    super.key,
    required this.profiles,
    required this.mainProfileId,
    required this.routes,
  });
  final List<ApiProfile> profiles;
  final String? mainProfileId;
  final Map<AiTask, AiTaskRoute> routes;
  @override
  State<TaskRoutesPage> createState() => _TaskRoutesPageState();
}

class _TaskRoutesPageState extends State<TaskRoutesPage> {
  final _form = GlobalKey<FormState>();
  String? _error;
  late final _apis = {
    for (final t in configurableAiTasks) t: widget.routes[t]?.profileId,
  };
  late final _models = {
    for (final t in configurableAiTasks)
      t: TextEditingController(text: widget.routes[t]?.model ?? ''),
  };
  @override
  void dispose() {
    for (final controller in _models.values) {
      controller.dispose();
    }
    super.dispose();
  }

  void _save() {
    if (!_form.currentState!.validate()) return;
    final routes = Map<AiTask, AiTaskRoute>.of(widget.routes);
    for (final task in configurableAiTasks) {
      final route = AiTaskRoute(
        profileId: _apis[task],
        model: _models[task]!.text.trim(),
      );
      try {
        route.validate();
      } on FormatException catch (error) {
        setState(() => _error = '${task.label}：${error.message}');
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(_error!)));
        return;
      }
      if (route.inherited) {
        routes.remove(task);
      } else {
        routes[task] = route;
      }
    }
    Navigator.pop(context, Map<AiTask, AiTaskRoute>.unmodifiable(routes));
  }

  @override
  Widget build(BuildContext context) => PaperPage(
    appBar: AppBar(
      title: const Text('按任务选择模型'),
      actions: [TextButton(onPressed: _save, child: const Text('保存'))],
    ),
    body: Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 720),
        child: Form(
          key: _form,
          child: ListView(
            padding: const EdgeInsets.all(20),
            children: [
              if (_error != null) Text(_error!),
              const Text('默认沿用本书 API 和接口中的模型。只填写模型标识时，继续使用所选接口的地址、密钥及请求设置。'),
              const SizedBox(height: 12),
              TextButton(
                onPressed: () => setState(() {
                  for (final task in configurableAiTasks) {
                    _apis[task] = null;
                    _models[task]!.clear();
                  }
                }),
                child: const Text('全部沿用本书'),
              ),
              for (final task in configurableAiTasks) _task(task),
            ],
          ),
        ),
      ),
    ),
  );

  Widget _task(AiTask task) {
    final selected = _apis[task];
    final main = widget.profiles
        .where((p) => p.id == widget.mainProfileId)
        .firstOrNull;
    final missing =
        selected != null && !widget.profiles.any((p) => p.id == selected);
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(task.label, style: Theme.of(context).textTheme.titleMedium),
            const SizedBox(height: 12),
            DropdownButtonFormField<String>(
              key: ValueKey('task-api-${task.name}-${selected ?? 'inherit'}'),
              initialValue: selected ?? '',
              isExpanded: true,
              decoration: const InputDecoration(labelText: '使用接口'),
              items: [
                DropdownMenuItem(
                  value: '',
                  child: Text(
                    task == AiTask.ideaSummary
                        ? '沿用小说资料解析的 API'
                        : task == AiTask.ideaDiscussion
                        ? '沿用整书聊天的 API'
                        : main == null
                        ? '沿用本书 API（尚未选择）'
                        : '沿用本书 · ${main.name}',
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                for (final profile in widget.profiles)
                  DropdownMenuItem(
                    value: profile.id,
                    child: Text(
                      '${profile.name} · ${profile.model}',
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                if (missing)
                  DropdownMenuItem(
                    value: selected,
                    enabled: false,
                    child: const Text('接口已移除，请重新选择'),
                  ),
              ],
              onChanged: (value) =>
                  setState(() => _apis[task] = value == '' ? null : value),
            ),
            const SizedBox(height: 12),
            TextFormField(
              key: ValueKey('task-model-${task.name}'),
              controller: _models[task],
              maxLength: 200,
              decoration: const InputDecoration(
                labelText: '模型标识',
                hintText: '留空沿用接口模型',
              ),
              validator: (value) {
                try {
                  AiTaskRoute(
                    profileId: _apis[task],
                    model: value ?? '',
                  ).validate();
                } on FormatException catch (e) {
                  return e.message;
                }
                return null;
              },
            ),
            if (missing) const Text('该任务暂时无法请求；重新选择后才能恢复，不会自动换用其他接口。'),
          ],
        ),
      ),
    );
  }
}
