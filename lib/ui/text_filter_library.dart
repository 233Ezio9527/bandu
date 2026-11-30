import 'package:flutter/material.dart';

import 'paper_page.dart';

import '../core/text_filter_policy.dart';
import '../data/filter_preview.dart';

class TextFilterLibrary extends StatefulWidget {
  const TextFilterLibrary({
    super.key,
    required this.loadRules,
    required this.saveRules,
    required this.canMutate,
    this.initialText = '',
    this.rebuildIndex,
    this.preview,
    this.cancelPreview,
    this.strict = true,
    this.aiOnly = false,
    this.templates,
  });
  final Future<List<TextFilterRule>> Function() loadRules;
  final Future<void> Function(List<TextFilterRule>) saveRules;
  final bool Function() canMutate;
  final String initialText;
  final Future<void> Function()? rebuildIndex;
  final Future<FilterPreviewResult> Function(
    List<TextFilterRule>,
    bool Function(),
    void Function(int, int),
  )?
  preview;
  final VoidCallback? cancelPreview;
  final bool strict;
  final bool aiOnly;
  final Future<List<TextFilterRule>?> Function(List<TextFilterRule>)? templates;
  @override
  State<TextFilterLibrary> createState() => _TextFilterLibraryState();
}

class _TextFilterLibraryState extends State<TextFilterLibrary>
    with WidgetsBindingObserver {
  final _text = TextEditingController();
  List<TextFilterRule> _rules = [];
  bool _loading = true, _saving = false, _dirty = false, _rebuilding = false;
  bool _caseSensitive = true, _ignoreWhitespace = true;
  bool _scanning = false, _revealUnread = false;
  int _previewEpoch = 0;
  FilterPreviewResult? _scanResult;
  String _error = '', _status = '', _preview = '';
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _text.text = widget.initialText;
    _load();
  }

  Future<void> _load() async {
    try {
      final rules = await widget.loadRules();
      final policy = TextFilterPolicy(rules);
      if (mounted) {
        setState(() {
          _rules = rules;
          _loading = false;
          _preview = policy.redact(widget.initialText);
        });
      }
    } catch (_) {
      if (mounted) {
        setState(() {
          _loading = false;
          _error = '过滤库读取失败；没有更改规则。';
        });
      }
    }
  }

  @override
  void dispose() {
    _previewEpoch++;
    widget.cancelPreview?.call();
    WidgetsBinding.instance.removeObserver(this);
    _text.dispose();
    super.dispose();
  }

  void _changed(List<TextFilterRule> rules) {
    try {
      final policy = TextFilterPolicy(rules);
      setState(() {
        _rules = rules;
        _scanResult = null;
        _revealUnread = false;
        _dirty = true;
        _error = '';
        _status = '更改尚未应用；点击保存后作用于本书。';
        _preview = widget.initialText.isEmpty
            ? ''
            : policy.redact(widget.initialText);
      });
    } catch (e) {
      setState(() => _error = e.toString());
    }
  }

  void _add() {
    final value = _text.text;
    if (_rules.any((r) => r.text == value)) {
      setState(() => _error = '已有相同规则，请在列表中启用或停用。');
      return;
    }
    final next = [
      ..._rules,
      TextFilterRule(
        value,
        caseSensitive: _caseSensitive,
        ignoreWhitespace: _ignoreWhitespace,
      ),
    ];
    try {
      TextFilterPolicy(next);
      _changed(next);
      _text.clear();
    } catch (e) {
      setState(() => _error = e.toString());
    }
  }

  Future<void> _edit(int index) async {
    final original = _rules[index],
        input = TextEditingController(text: _rules[index].text);
    var sensitive = original.caseSensitive,
        whitespace = original.ignoreWhitespace,
        error = '';
    final value = await showDialog<TextFilterRule>(
      context: context,
      builder: (c) => StatefulBuilder(
        builder: (c, change) => AlertDialog(
          scrollable: true,
          title: const Text('编辑过滤规则'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: input,
                minLines: 2,
                maxLines: 5,
                maxLength: 2048,
                decoration: const InputDecoration(labelText: '过滤文本'),
              ),
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('英文区分大小写'),
                value: sensitive,
                onChanged: (v) => change(() => sensitive = v!),
              ),
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('忽略多余空格和换行'),
                value: whitespace,
                onChanged: (v) => change(() => whitespace = v!),
              ),
              if (error.isNotEmpty)
                Text(
                  error,
                  style: TextStyle(color: Theme.of(c).colorScheme.error),
                ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(c),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () {
                final candidate = original.copyWith(
                      text: input.text,
                      caseSensitive: sensitive,
                      ignoreWhitespace: whitespace,
                    ),
                    next = [..._rules];
                next[index] = candidate;
                try {
                  TextFilterPolicy(next);
                  Navigator.pop(c, candidate);
                } catch (e) {
                  change(() => error = e.toString());
                }
              },
              child: const Text('保存这条规则'),
            ),
          ],
        ),
      ),
    );
    if (value != null && mounted) {
      final next = [..._rules];
      next[index] = value;
      _changed(next);
    }
    // Dialog fields can remain mounted during the closing transition.
    await Future<void>.delayed(const Duration(milliseconds: 300));
    input.dispose();
  }

  Future<void> _remove(int index) async {
    final rule = _rules[index];
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('移除这条规则？'),
        content: const Text('保存后，受这条规则影响的原文会重新显示。原始文件不会被删除或改写。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(c, true),
            child: const Text('移除规则'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    final copy = [..._rules]..removeAt(index);
    _changed(copy);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: const Text('规则已从待保存列表移除'),
        action: SnackBarAction(
          label: '撤销',
          onPressed: () {
            if (mounted && !_saving && !_rebuilding && !_scanning) {
              final restored = [..._rules];
              restored.insert(index.clamp(0, restored.length), rule);
              _changed(restored);
            }
          },
        ),
      ),
    );
  }

  Future<void> _save() async {
    if (_saving || _rebuilding || _scanning || !widget.canMutate()) return;
    if (_dirty &&
        widget.preview != null &&
        _rules.any((r) => r.enabled) &&
        _scanResult == null) {
      setState(() => _error = '请先预览本次规则的全书命中，再保存应用。');
      return;
    }
    try {
      TextFilterPolicy(_rules);
      setState(() {
        _saving = true;
        _error = '';
      });
      await widget.saveRules(List.of(_rules));
      if (mounted) {
        setState(() => _dirty = false);
        Navigator.pop(context, true);
      }
    } catch (e) {
      if (mounted) {
        setState(
          () => _error = e is StateError
              ? e.message.toString()
              : '保存过滤库失败，原规则保留。',
        );
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _rebuild() async {
    if (widget.rebuildIndex == null ||
        _saving ||
        _rebuilding ||
        _scanning ||
        _dirty ||
        !widget.canMutate()) {
      return;
    }
    setState(() {
      _rebuilding = true;
      _error = '';
      _status = '正在重建本地已读索引，不请求 AI。';
    });
    try {
      await widget.rebuildIndex!();
      if (mounted) setState(() => _status = '本地已读索引已重建；没有重新请求 AI 解析。');
    } catch (_) {
      if (mounted) setState(() => _error = '本地索引重建未完成，稍后可重试。');
    } finally {
      if (mounted) setState(() => _rebuilding = false);
    }
  }

  Future<void> _back(bool popped) async {
    if (popped || _saving || _rebuilding || !_dirty) {
      return;
    }
    if (_scanning) {
      _cancelScan();
    }
    final discard = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('放弃未保存的过滤更改？'),
        content: const Text('书中当前使用的规则保持原样。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c, false),
            child: const Text('继续编辑'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(c, true),
            child: const Text('放弃更改'),
          ),
        ],
      ),
    );
    if (discard == true && mounted) Navigator.pop(context, false);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed && _scanning) {
      _cancelScan();
    }
  }

  void _cancelScan() {
    _previewEpoch++;
    widget.cancelPreview?.call();
    if (mounted) {
      setState(() {
        _scanning = false;
        _status = '预览已暂停，当前使用的规则不变。';
      });
    }
  }

  Future<void> _scan() async {
    if (widget.preview == null ||
        _scanning ||
        _saving ||
        _rebuilding ||
        !widget.canMutate()) {
      return;
    }
    final epoch = ++_previewEpoch;
    setState(() {
      _scanning = true;
      _error = '';
      _scanResult = null;
      _status = '正在预览全书命中，不调用 AI…';
    });
    try {
      final result = await widget.preview!(
        List.of(_rules),
        () => !mounted || epoch != _previewEpoch,
        (done, total) {
          if (mounted && epoch == _previewEpoch) {
            setState(() => _status = '正在预览：$done / $total 个原文单元');
          }
        },
      );
      if (mounted && epoch == _previewEpoch) {
        setState(() {
          _scanResult = result;
          _revealUnread = false;
          _status = _dirty ? '预览完成；尚未保存本次更改。' : '预览完成；没有修改已保存规则。';
        });
      }
    } catch (e) {
      if (mounted && epoch == _previewEpoch) {
        setState(
          () => _error = e is StateError ? e.message.toString() : '预览失败，原规则保留。',
        );
      }
    } finally {
      if (mounted && epoch == _previewEpoch) {
        setState(() => _scanning = false);
      }
    }
  }

  Future<void> _showUnread() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('查看全书命中明细？'),
        content: const Text('这些片段可能来自未读内容。查看不会标记已读，也不会扩大 AI 允许使用的范围。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(c, true),
            child: const Text('查看明细'),
          ),
        ],
      ),
    );
    if (confirmed == true && mounted) {
      setState(() => _revealUnread = true);
    }
  }

  Future<void> _templates() async {
    if (widget.templates == null ||
        _loading ||
        _saving ||
        _rebuilding ||
        _scanning) {
      return;
    }
    setState(() => _saving = true);
    try {
      final value = await widget.templates!(List.unmodifiable(_rules));
      if (value != null && mounted) {
        TextFilterPolicy(value);
        _changed(value);
        setState(() => _status = '模板已载入草稿，预览并保存后才应用到本书。');
      }
    } catch (e) {
      if (mounted) setState(() => _error = e.toString());
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_saving && !_rebuilding && !_dirty,
    onPopInvokedWithResult: (popped, result) => _back(popped),
    child: PaperPage(
      appBar: AppBar(
        title: const Text('本书过滤库'),
        actions: [
          if (widget.templates != null)
            IconButton(
              tooltip: '通用过滤模板',
              onPressed: _loading || _saving || _scanning || _rebuilding
                  ? null
                  : _templates,
              icon: const Icon(Icons.bookmarks_outlined),
            ),
        ],
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              padding: const EdgeInsets.all(20),
              children: [
                Text(
                  widget.aiOnly
                      ? '普通文本匹配，仅对 PDF 的 AI 原文输入和文本检索生效。页面保留原排版，不遮挡图片或水印。'
                      : '普通文本匹配，默认忽略多余空格和换行、英文区分大小写；每条规则可单独修改。本版不使用正则。保存后对本书阅读和新的 AI 原文输入生效。',
                ),
                const SizedBox(height: 16),
                TextField(
                  controller: _text,
                  key: const ValueKey('filter-text'),
                  enabled: !_saving && !_rebuilding,
                  minLines: 2,
                  maxLines: 5,
                  maxLength: 2048,
                  decoration: const InputDecoration(labelText: '要隐藏的完整文本'),
                ),
                Align(
                  alignment: Alignment.centerLeft,
                  child: OutlinedButton(
                    onPressed: _saving || _rebuilding || _scanning
                        ? null
                        : _add,
                    child: const Text('添加到过滤库'),
                  ),
                ),
                CheckboxListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('新规则：英文区分大小写'),
                  value: _caseSensitive,
                  onChanged: _saving || _rebuilding || _scanning
                      ? null
                      : (v) => setState(() => _caseSensitive = v!),
                ),
                CheckboxListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('新规则：忽略多余空格和换行'),
                  value: _ignoreWhitespace,
                  onChanged: _saving || _rebuilding || _scanning
                      ? null
                      : (v) => setState(() => _ignoreWhitespace = v!),
                ),
                const SizedBox(height: 8),
                Text(
                  '共 ${_rules.length} 条 · 已启用 ${_rules.where((r) => r.enabled).length} 条',
                ),
                const Text(
                  '原文和引用坐标保留，可随时停用或移除规则。旧解释与拆书结果保留，不会自动重新解析；涉及新过滤文本的旧话题需要重新生成后再追问。',
                ),
                if (_status.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: Text(_status),
                  ),
                if (_error.isNotEmpty)
                  Text(
                    _error,
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.error,
                    ),
                  ),
                if (_saving || _rebuilding || _scanning)
                  const LinearProgressIndicator(),
                Wrap(
                  spacing: 8,
                  children: [
                    FilledButton(
                      onPressed: _saving || _rebuilding || _scanning
                          ? null
                          : _save,
                      child: const Text('保存并应用过滤'),
                    ),
                    if (widget.preview != null)
                      OutlinedButton(
                        onPressed: _saving || _rebuilding || _scanning
                            ? null
                            : _scan,
                        child: const Text('预览全书命中'),
                      ),
                    if (_scanning)
                      TextButton(
                        onPressed: _cancelScan,
                        child: const Text('取消预览'),
                      ),
                    if (widget.rebuildIndex != null)
                      TextButton(
                        onPressed: _saving || _rebuilding || _scanning || _dirty
                            ? null
                            : _rebuild,
                        child: const Text('重建本地已读索引'),
                      ),
                  ],
                ),
                if (_scanResult != null) ...[
                  Text(
                    widget.strict && !_revealUnread
                        ? '全书预览已完成 · 统计与未读明细已折叠'
                        : '本次预览：${_scanResult!.counts.fold<int>(0, (n, c) => n + c)} 次命中（含重叠，规则分别计数）',
                    key: const ValueKey('filter-preview-result'),
                  ),
                  const Text('示例最多显示每种匹配方式的前 20 条；可出现重复或包含关系。规则会作用于全书。'),
                  if (widget.strict && !_revealUnread)
                    TextButton(
                      onPressed: _showUnread,
                      child: const Text('未读明细已折叠 · 主动查看'),
                    ),
                  for (final example in _scanResult!.examples)
                    if (example.permitted || _revealUnread)
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 8),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              '规则 ${example.rule + 1} · 原文 [${example.source.start}, ${example.source.end})',
                            ),
                            SelectableText(example.source.text, maxLines: 3),
                          ],
                        ),
                      ),
                ],
                if (widget.initialText.isNotEmpty) ...[
                  const Divider(),
                  const Text('当前选文预览'),
                  Text(
                    _preview.isEmpty && _rules.isEmpty
                        ? widget.initialText
                        : _preview.isEmpty
                        ? '这段文本将全部隐藏。'
                        : _preview,
                  ),
                ],
                const Divider(height: 24),
                for (var i = 0; i < _rules.length; i++)
                  Card(
                    child: Padding(
                      padding: const EdgeInsets.all(8),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Expanded(
                                child: SwitchListTile(
                                  contentPadding: EdgeInsets.zero,
                                  title: Text('规则 ${i + 1}'),
                                  value: _rules[i].enabled,
                                  onChanged: _saving || _rebuilding || _scanning
                                      ? null
                                      : (v) {
                                          final next = [..._rules];
                                          next[i] = next[i].copyWith(
                                            enabled: v,
                                          );
                                          _changed(next);
                                        },
                                ),
                              ),
                              IconButton(
                                tooltip: '编辑规则 ${i + 1}',
                                onPressed: _saving || _rebuilding || _scanning
                                    ? null
                                    : () => _edit(i),
                                icon: const Icon(Icons.edit_outlined),
                              ),
                              IconButton(
                                tooltip: '移除规则 ${i + 1}',
                                onPressed: _saving || _rebuilding || _scanning
                                    ? null
                                    : () => _remove(i),
                                icon: const Icon(Icons.delete_outline),
                              ),
                            ],
                          ),
                          SelectableText(_rules[i].text, maxLines: 5),
                          if (_scanResult != null &&
                              (!widget.strict || _revealUnread))
                            Text('本次命中 ${_scanResult!.counts[i]} 次'),
                          CheckboxListTile(
                            contentPadding: EdgeInsets.zero,
                            title: const Text('英文区分大小写'),
                            value: _rules[i].caseSensitive,
                            onChanged: _saving || _rebuilding || _scanning
                                ? null
                                : (v) {
                                    final next = [..._rules];
                                    next[i] = next[i].copyWith(
                                      caseSensitive: v!,
                                    );
                                    _changed(next);
                                  },
                          ),
                          CheckboxListTile(
                            contentPadding: EdgeInsets.zero,
                            title: const Text('忽略多余空格和换行'),
                            value: _rules[i].ignoreWhitespace,
                            onChanged: _saving || _rebuilding || _scanning
                                ? null
                                : (v) {
                                    final next = [..._rules];
                                    next[i] = next[i].copyWith(
                                      ignoreWhitespace: v!,
                                    );
                                    _changed(next);
                                  },
                          ),
                        ],
                      ),
                    ),
                  ),
              ],
            ),
    ),
  );
}
