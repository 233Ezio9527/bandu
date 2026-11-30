import 'package:flutter/material.dart';

import 'paper_page.dart';

import 'copy_text.dart';

import '../ai/models.dart';
import '../ai/repository.dart';
import 'ai_markdown.dart';
import 'idea_label.dart';
import '../core/text_blocks.dart';
import 'scoped_explanation.dart';
import 'explanation_compare.dart';

String explanationStatus(String status) => switch (status) {
  'running' => '正在生成',
  'queued' => '等待前文完成',
  'complete' => '已完成',
  'failed' => '生成失败',
  'paused' => '已暂停',
  'stopped' => '已停止',
  'limited' => '达到回答上限',
  _ => status,
};

class ExplanationView extends StatelessWidget {
  const ExplanationView({
    super.key,
    required this.value,
    this.onRegenerate,
    this.onDiscuss,
    this.onSource,
    this.onIdea,
    this.scopeKey,
    this.canDisplay,
    this.scopeChanges,
  });
  final AiExplanation value;
  final VoidCallback? onRegenerate;
  final VoidCallback? onDiscuss;
  final ValueChanged<SourceSelection>? onSource;
  final ValueChanged<String>? onIdea;
  final Object? scopeKey;
  final Future<bool> Function(AiExplanation)? canDisplay;
  final Listenable? scopeChanges;
  @override
  Widget build(BuildContext context) => ScopedExplanation(
    value: value,
    scopeKey: scopeKey,
    check: canDisplay,
    scopeChanges: scopeChanges,
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          '${explanationStatus(value.status)} · ${value.profile.model}',
          style: Theme.of(context).textTheme.labelLarge
              ?.copyWith(color: Theme.of(context).colorScheme.primary),
        ),
        Tooltip(
          message: '原文位置 [${value.source.start}, ${value.source.end})',
          child: Text(
            value.settings.intents.isEmpty
                ? '选文解读'
                : value.settings.intents.join('、'),
            style: Theme.of(context).textTheme.bodySmall,
          ),
        ),
        if (onSource != null && value.source.end > value.source.start)
          TextButton.icon(
            key: ValueKey(('explanation-primary-source', value.id)),
            onPressed: () => onSource!(value.source),
            icon: const Icon(Icons.menu_book_outlined, size: 16),
            label: const Text('回到本次原文'),
          ),
        if (value.parentId != null) Text('重新生成 · 保留原版本 #${value.parentId}'),
        if (value.question.isNotEmpty)
          SelectableText(
            '${value.wholeBookChat ? '问题' : '追问'}：${value.question}',
            style: Theme.of(context).textTheme.titleMedium
                ?.copyWith(fontFamily: 'SimSun', height: 1.6),
          ),
        if (value.contextTruncated) const Text('较早对话未全部发送，本次使用最近的分支前文。'),
        if (value.recallSearched && value.recallSources.isEmpty)
          const Text('本次未找到相关的允许已读片段；不代表书中不存在，缺少前文时需要说明依据不足。'),
        if (value.recallSources.isNotEmpty)
          ExpansionTile(
            tilePadding: EdgeInsets.zero,
            title: Text('本次附带 ${value.recallSources.length} 段已读资料 · 查看出处'),
            children: [
              for (var i = 0; i < value.recallSources.length; i++)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 8),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'R${i + 1} · [${value.recallSources[i].start}, ${value.recallSources[i].end})',
                      ),
                      SelectableText(
                        value.recallSources[i].displayText,
                        style: const TextStyle(height: 1.6),
                      ),
                      for (final material in value.materials.where(
                        (m) => sameSource(m.source, value.recallSources[i]),
                      )) ...[
                        const SizedBox(height: 8),
                        const Text('AI 整理资料（可能误读，以以上原文为准）'),
                        SelectableText(material.summary),
                        for (final fact in material.facts)
                          SelectableText(
                            '${fact['kind']} · ${fact['name']}${fact['certainty'] == 'inference' ? '（推测）' : ''}：${fact['text']}\n原文：“${fact['quote']}”',
                          ),
                      ],
                      if (onSource != null)
                        TextButton(
                          onPressed: () => onSource!(value.recallSources[i]),
                          child: const Text('回到这段原文'),
                        ),
                    ],
                  ),
                ),
            ],
          ),
        const SizedBox(height: 8),
        if (value.content.isEmpty)
          const Text('正在等待接口返回…')
        else
          AiMarkdown(
            key: ValueKey('answer-${value.id}'),
            data: value.content,
            onIdea: onIdea,
          ),
        const SizedBox(height: 8),
        if (value.error.isNotEmpty)
          Text(
            value.error,
            style: TextStyle(color: Theme.of(context).colorScheme.error),
          ),
        if (value.usage != null)
          Text(
            '用量 ${value.usage} token · 请求 ${value.attempts} 次',
            style: Theme.of(context).textTheme.bodySmall,
          ),
        if (value.usage == null && value.status != 'running')
          Text('接口未返回实际用量', style: Theme.of(context).textTheme.bodySmall),
        Wrap(
          spacing: 4,
          runSpacing: 2,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            if (onIdea != null && value.content.isNotEmpty)
              TextButton(
                onPressed: () => onIdea!(value.content),
                child: const IdeaLabel(),
              ),
            if (value.content.isNotEmpty)
              TextButton.icon(
                onPressed: () => copyTextForUser(context, value.content),
                icon: const Icon(Icons.copy, size: 16),
                label: const Text('复制 Markdown'),
              ),
            if (onRegenerate != null)
              TextButton(
                onPressed: onRegenerate,
                child: const Text('重新生成 · 保留此版本'),
              ),
            if (onDiscuss != null)
              TextButton.icon(
                onPressed: onDiscuss,
                icon: const Icon(Icons.chat_bubble_outline, size: 18),
                label: const Text('追问 / 继续讨论'),
              ),
          ],
        ),
      ],
    ),
  );
}

class ExplanationHistoryPage extends StatefulWidget {
  const ExplanationHistoryPage({
    super.key,
    required this.repository,
    required this.bookId,
    this.onRegenerate,
    this.onDiscuss,
    this.topic,
    this.onSource,
    this.onIdea,
    this.scopeKey,
    this.canDisplay,
    this.scopeChanges,
    this.wholeBookChat,
  });
  final AiRepository repository;
  final int bookId;
  final ValueChanged<AiExplanation>? onRegenerate;
  final ValueChanged<AiExplanation>? onDiscuss;
  final int? topic;
  final ValueChanged<SourceSelection>? onSource;
  final void Function(AiExplanation, String)? onIdea;
  final Object? scopeKey;
  final Future<bool> Function(AiExplanation)? canDisplay;
  final Listenable? scopeChanges;
  final bool? wholeBookChat;
  @override
  State<ExplanationHistoryPage> createState() => _ExplanationHistoryPageState();
}

class _ExplanationHistoryPageState extends State<ExplanationHistoryPage> {
  final List<AiExplanation> _items = [];
  final List<int?> _cursors = [null];
  int _page = 0;
  bool _busy = false, _more = true;
  String? _error;
  final _selected = <int, AiExplanation>{};
  void _pick(AiExplanation value, bool selected) {
    if (selected && _selected.length >= 2) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('请先取消一个版本，再选择其他记录。')));
      return;
    }
    setState(() {
      if (selected) {
        _selected[value.id] = value;
      } else {
        _selected.remove(value.id);
      }
    });
  }

  Future<void> _compare() async {
    if (_selected.length != 2) {
      return;
    }
    final pair = _selected.values.toList()
      ..sort((a, b) => a.id.compareTo(b.id));
    await Navigator.push<void>(
      context,
      MaterialPageRoute(
        builder: (_) => ExplanationComparison(
          first: pair[0],
          second: pair[1],
          scopeKey: widget.scopeKey,
          check: widget.canDisplay,
          scopeChanges: widget.scopeChanges,
        ),
      ),
    );
  }

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load({int? page}) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      final target = page ?? _page;
      final rows = await widget.repository.history(
        widget.bookId,
        before: _cursors[target],
        topic: widget.topic,
        wholeBookChat: widget.wholeBookChat,
      );
      if (mounted) {
        setState(() {
          _items
            ..clear()
            ..addAll(rows);
          _page = target;
          _more = rows.length == 20;
          _error = null;
        });
      }
    } catch (_) {
      if (mounted) setState(() => _error = '历史读取失败');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _next() {
    if (_items.isEmpty) return;
    if (_cursors.length <= _page + 1) {
      _cursors.add(_items.last.id);
    } else {
      _cursors[_page + 1] = _items.last.id;
    }
    _load(page: _page + 1);
  }

  @override
  Widget build(BuildContext context) => PaperPage(
    appBar: AppBar(
      title: Text(
        widget.topic == null
            ? (widget.wholeBookChat == true ? '整书聊天历史' : '解释历史')
            : '话题 #${widget.topic} · 分支与版本',
      ),
      actions: [
        TextButton.icon(
          onPressed: _selected.length == 2 ? _compare : null,
          icon: const Icon(Icons.compare_arrows),
          label: Text('对比 ${_selected.length}/2'),
        ),
      ],
    ),
    body: ListView.builder(
      padding: const EdgeInsets.all(16),
      itemCount: _items.length + 1,
      itemBuilder: (context, index) {
        if (index == _items.length) {
          return Column(
            children: [
              if (_error != null) Text(_error!),
              if (_items.isEmpty && !_busy) const Text('还没有解释。选中原文后点击“解释选文”。'),
              if (_more)
                TextButton(
                  onPressed: _busy ? null : _next,
                  child: Text(_busy ? '正在读取…' : '较早的解释'),
                ),
              if (_page > 0)
                TextButton(
                  onPressed: _busy ? null : () => _load(page: _page - 1),
                  child: const Text('较新的解释'),
                ),
            ],
          );
        }
        final item = _items[index];
        return Card(
          child: ExpansionTile(
            key: ValueKey(item.id),
            title: Text(
              '#${item.id} · ${explanationStatus(item.status)} · ${item.profile.name}',
            ),
            leading: Checkbox(
              value: _selected.containsKey(item.id),
              onChanged: item.status == 'running' || item.status == 'queued'
                  ? null
                  : (v) => _pick(item, v!),
            ),
            subtitle: Text(
              '${item.created.toLocal().toString().split('.').first}\n'
              '${item.question.isEmpty ? '原文解释' : '追问记录'}'
              '${item.replyTo == null ? '' : ' · 回复 #${item.replyTo}'}\n'
              '原文 [${item.source.start}, ${item.source.end}) · 点击主动展开历史',
            ),
            children: [
              Padding(
                padding: const EdgeInsets.all(16),
                child: ExplanationView(
                  value: item,
                  scopeKey: widget.scopeKey,
                  canDisplay: widget.canDisplay,
                  scopeChanges: widget.scopeChanges,
                  onSource: widget.onSource,
                  onIdea: widget.onIdea == null
                      ? null
                      : (text) => widget.onIdea!(item, text),
                  onDiscuss: widget.onDiscuss == null
                      ? null
                      : () {
                          Navigator.pop(context);
                          widget.onDiscuss!(item);
                        },
                  onRegenerate: widget.onRegenerate == null
                      ? null
                      : () {
                          Navigator.pop(context);
                          widget.onRegenerate!(item);
                        },
                ),
              ),
            ],
          ),
        );
      },
    ),
  );
}
