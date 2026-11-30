import 'package:flutter/material.dart';

import 'paper_page.dart';

import '../ai/models.dart';
import '../ai/task_routes.dart';
import 'ai_markdown.dart';
import 'scoped_explanation.dart';
import 'copy_text.dart';

class ExplanationComparison extends StatelessWidget {
  const ExplanationComparison({
    super.key,
    required this.first,
    required this.second,
    required this.scopeKey,
    this.check,
    this.scopeChanges,
  });
  final AiExplanation first, second;
  final Object? scopeKey;
  final Future<bool> Function(AiExplanation)? check;
  final Listenable? scopeChanges;
  Widget _version(BuildContext context, AiExplanation value) {
    final settings = value.settings;
    final task = value.wholeBookChat
        ? AiTask.wholeBookChat
        : value.replyTo != null
        ? AiTask.followUp
        : AiTask.explanation;
    final effectivePrompt = settings.promptForTask(task);
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '版本 #${value.id}',
              style: Theme.of(context).textTheme.titleMedium,
            ),
            Text('${value.profile.name} · ${value.profile.model}'),
            Text(
              value.created
                  .toLocal()
                  .toIso8601String()
                  .split('.')
                  .first
                  .replaceFirst('T', ' '),
            ),
            Text('原文 [${value.source.start}, ${value.source.end})'),
            Text(
              '任务：${value.question.isEmpty ? settings.intents.join('、') : '追问记录'}',
            ),
            Text(
              '长度：${settings.length} · 语气：${settings.tone} · 延伸：${settings.extension}',
            ),
            const Divider(),
            ScopedExplanation(
              value: value,
              scopeKey: scopeKey,
              check: check,
              scopeChanges: scopeChanges,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (value.question.isNotEmpty)
                    SelectableText('追问：${value.question}'),
                  if (effectivePrompt.isNotEmpty)
                    ExpansionTile(
                      tilePadding: EdgeInsets.zero,
                      title: const Text('当时的自定义提示词'),
                      children: [SelectableText(effectivePrompt)],
                    ),
                  if (value.content.isEmpty)
                    const Text('这版还没有输出正文。')
                  else
                    AiMarkdown(data: value.content),
                  if (value.error.isNotEmpty) Text(value.error),
                  TextButton.icon(
                    onPressed: () => copyTextForUser(context, value.content),
                    icon: const Icon(Icons.copy),
                    label: const Text('复制这一版 Markdown'),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) => PaperPage(
    appBar: AppBar(title: const Text('解释版本对比')),
    body: LayoutBuilder(
      builder: (context, constraints) {
        final differentSource =
            first.source.bookId != second.source.bookId ||
            first.source.start != second.source.start ||
            first.source.end != second.source.end;
        final notice = differentSource
            ? const Padding(
                padding: EdgeInsets.all(12),
                child: Text('两条记录的原文范围不同，内容和配置分别显示。'),
              )
            : const SizedBox.shrink();
        if (constraints.maxWidth >= 900) {
          return Column(
            children: [
              notice,
              Expanded(
                child: Row(
                  key: const ValueKey('comparison-columns'),
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(
                      child: SingleChildScrollView(
                        padding: const EdgeInsets.all(8),
                        child: _version(context, first),
                      ),
                    ),
                    Expanded(
                      child: SingleChildScrollView(
                        padding: const EdgeInsets.all(8),
                        child: _version(context, second),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          );
        }
        return ListView(
          key: const ValueKey('comparison-stack'),
          padding: const EdgeInsets.all(8),
          children: [
            notice,
            _version(context, first),
            _version(context, second),
          ],
        );
      },
    ),
  );
}
