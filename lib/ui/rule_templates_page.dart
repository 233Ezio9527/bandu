import 'package:flutter/material.dart';

import 'paper_page.dart';

import '../data/reader_store.dart';

class RuleTemplateChoice {
  const RuleTemplateChoice(this.value, {this.merge = false});
  final RuleTemplate value;
  final bool merge;
}

/// Loading returns a draft only. The owning book page still previews and asks
/// for application, so editing shared templates never silently changes books.
class RuleTemplatesPage extends StatefulWidget {
  const RuleTemplatesPage({
    super.key,
    required this.store,
    required this.kind,
    required this.draft,
  });
  final ReaderStore store;
  final String kind;
  final Map<String, dynamic> draft;
  @override
  State<RuleTemplatesPage> createState() => _RuleTemplatesPageState();
}

class _RuleTemplatesPageState extends State<RuleTemplatesPage> {
  List<RuleTemplate> _items = [];
  final _previous = <String?>[];
  String? _after, _error;
  String? _status;
  bool _loading = true, _busy = false;
  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final values = await widget.store.ruleTemplates(
        widget.kind,
        after: _after,
      );
      if (mounted) setState(() => _items = values);
    } catch (_) {
      if (mounted) setState(() => _error = '模板读取失败，请重试');
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<bool> _confirm(String title, String body, String action) async =>
      await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text(title),
          content: Text(body),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: Text(action),
            ),
          ],
        ),
      ) ==
      true;
  Future<void> _save() async {
    final name = await showDialog<String>(
      context: context,
      builder: (_) => const _TemplateName(),
    );
    if (name == null || !mounted) return;
    setState(() => _busy = true);
    try {
      final exists = await widget.store.hasRuleTemplate(widget.kind, name);
      if (!mounted) return;
      if (exists &&
          !await _confirm(
            '替换同名模板？',
            '将“$name”替换为当前草稿；已经使用此模板的书籍配置不会改变。',
            '替换模板',
          )) {
        return;
      }
      await widget.store.saveRuleTemplate(
        widget.kind,
        name,
        widget.draft,
        replace: exists,
      );
      if (mounted) {
        _status = '模板“$name”已保存';
        _after = null;
        _previous.clear();
        await _load();
      }
    } catch (e) {
      if (mounted) {
        setState(
          () => _error = e is ArgumentError || e is StateError
              ? e.toString()
              : '模板保存失败',
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _delete(RuleTemplate value) async {
    if (!await _confirm('删除模板？', '删除“${value.name}”；已经保存到书籍的规则保留。', '删除模板') ||
        !mounted) {
      return;
    }
    setState(() => _busy = true);
    try {
      await widget.store.deleteRuleTemplate(widget.kind, value.name);
      if (mounted) await _load();
    } catch (_) {
      if (mounted) setState(() => _error = '模板删除失败，请重试');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => PaperPage(
    resizeToAvoidBottomInset: false,
    appBar: AppBar(title: Text(widget.kind == 'filters' ? '通用过滤模板' : '通用章节模板')),
    body: SafeArea(
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.all(12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text('载入仅修改当前书的草稿，预览并应用后才生效。模板独立保存，后续修改不会联动其他书。'),
                TextButton.icon(
                  onPressed: _loading || _busy ? null : _save,
                  icon: const Icon(Icons.save_outlined),
                  label: const Text('将当前草稿保存为模板'),
                ),
                if (_status != null) Text(_status!),
              ],
            ),
          ),
          if (_error != null)
            Padding(
              padding: const EdgeInsets.all(12),
              child: Row(
                children: [
                  Expanded(child: Text(_error!)),
                  TextButton(
                    onPressed: _busy ? null : _load,
                    child: const Text('重试'),
                  ),
                ],
              ),
            ),
          Expanded(
            child: _loading
                ? const Center(child: CircularProgressIndicator())
                : _items.isEmpty
                ? const Center(child: Text('这一页还没有模板'))
                : ListView.builder(
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    itemCount: _items.length,
                    itemBuilder: (context, index) {
                      final value = _items[index];
                      return Card(
                        child: Padding(
                          padding: const EdgeInsets.all(12),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Row(
                                children: [
                                  Expanded(child: Text(value.name)),
                                  IconButton(
                                    tooltip: '删除模板',
                                    onPressed: _busy
                                        ? null
                                        : () => _delete(value),
                                    icon: const Icon(Icons.delete_outline),
                                  ),
                                ],
                              ),
                              Text(
                                value.kind == 'filters'
                                    ? '${value.filters.length} 条过滤规则'
                                    : '无标题每段约 ${value.chapters.segmentUnits} 原文单元',
                              ),
                              ExpansionTile(
                                tilePadding: EdgeInsets.zero,
                                title: const Text('查看模板内容'),
                                children: [
                                  if (value.kind == 'filters') ...[
                                    for (final rule in value.filters)
                                      ListTile(
                                        dense: true,
                                        title: SelectableText(rule.text),
                                        subtitle: Text(
                                          '${rule.enabled ? '启用' : '停用'} · ${rule.caseSensitive ? '区分英文大小写' : '忽略英文大小写'} · ${rule.ignoreWhitespace ? '忽略空白' : '保留空白'}',
                                        ),
                                      ),
                                  ] else
                                    SelectableText(
                                      '${value.chapters.pattern}\n\n${value.chapters.examples.join('\n')}',
                                    ),
                                ],
                              ),
                              Wrap(
                                spacing: 8,
                                children: [
                                  TextButton(
                                    onPressed: _busy
                                        ? null
                                        : () => Navigator.pop(
                                            context,
                                            RuleTemplateChoice(value),
                                          ),
                                    child: const Text('载入草稿'),
                                  ),
                                  if (value.kind == 'filters')
                                    TextButton(
                                      onPressed: _busy
                                          ? null
                                          : () => Navigator.pop(
                                              context,
                                              RuleTemplateChoice(
                                                value,
                                                merge: true,
                                              ),
                                            ),
                                      child: const Text('合并到草稿'),
                                    ),
                                ],
                              ),
                            ],
                          ),
                        ),
                      );
                    },
                  ),
          ),
          Padding(
            padding: const EdgeInsets.all(8),
            child: Wrap(
              spacing: 12,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                TextButton(
                  onPressed: _loading || _busy || _previous.isEmpty
                      ? null
                      : () {
                          _after = _previous.removeLast();
                          _load();
                        },
                  child: const Text('上一页'),
                ),
                Text('每页最多 20 个 · 第 ${_previous.length + 1} 页'),
                TextButton(
                  onPressed: _loading || _busy || _items.length < 20
                      ? null
                      : () {
                          _previous.add(_after);
                          _after = _items.last.name;
                          _load();
                        },
                  child: const Text('下一页'),
                ),
              ],
            ),
          ),
        ],
      ),
    ),
  );
}

class _TemplateName extends StatefulWidget {
  const _TemplateName();
  @override
  State<_TemplateName> createState() => _TemplateNameState();
}

class _TemplateNameState extends State<_TemplateName> {
  final _name = TextEditingController();
  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('模板名称'),
    content: SingleChildScrollView(
      child: TextField(
        controller: _name,
        maxLength: 60,
        autofocus: true,
        decoration: const InputDecoration(labelText: '名称'),
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('取消'),
      ),
      FilledButton(
        onPressed: () => Navigator.pop(context, _name.text.trim()),
        child: const Text('保存模板'),
      ),
    ],
  );
}
