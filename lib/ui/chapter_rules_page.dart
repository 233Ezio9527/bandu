import 'package:flutter/material.dart';

import 'paper_page.dart';

import '../ai/chapter_assistant.dart';
import '../core/chapter_pattern.dart';
import '../core/ingest_worker.dart' show ImportCancelled;
import '../data/chapter_rules.dart';
import '../data/reader_store.dart';
import '../data/shelf_repository.dart';
import '../data/chapter_visibility.dart';
import '../core/read_scope.dart';
import 'rule_templates_page.dart';

class ChapterRulesPage extends StatefulWidget {
  const ChapterRulesPage({
    super.key,
    required this.store,
    required this.repository,
    required this.book,
    this.initialExample = '',
    this.suggestPattern,
    this.estimatePattern,
    this.cancelSuggestion,
    this.hideUnreadTitles = false,
    this.ceiling = 0,
    this.visible = const [],
  });
  final ReaderStore store;
  final ShelfRepository repository;
  final BookEntry book;
  final bool hideUnreadTitles;
  final int ceiling;
  final List<SourceRange> visible;
  final String initialExample;
  final Future<String> Function(List<String>, ChapterRuleEstimate?)?
  suggestPattern;
  final Future<ChapterRuleEstimate> Function(List<String>)? estimatePattern;
  final VoidCallback? cancelSuggestion;
  @override
  State<ChapterRulesPage> createState() => _ChapterRulesPageState();
}

class _ChapterRulesPageState extends State<ChapterRulesPage>
    with WidgetsBindingObserver {
  final _pattern = TextEditingController(), _examples = TextEditingController();
  final _segmentUnits = TextEditingController(text: '3000');
  ChapterPreview? _preview;
  Set<int> _visibleTitles = {};
  ChapterRuleJob? _job;
  bool _loading = true, _busy = false, _case = false, _applying = false;
  bool _hasUndo = false;
  String _error = '', _status = '';
  double? _progress;
  int _suggestEpoch = 0;
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _load();
  }

  Future<void> _load() async {
    try {
      final value = await widget.repository.chapterPreferences(widget.book.id);
      final hasUndo = await widget.store.hasChapterUndo(widget.book.id);
      if (!mounted) return;
      final examples = [...value.examples];
      if (widget.initialExample.isNotEmpty &&
          !examples.contains(widget.initialExample)) {
        if (examples.length < 20) {
          examples.add(widget.initialExample);
        } else {
          _error = '已有 20 个标题示例，请删除部分后添加';
        }
      }
      setState(() {
        _pattern.text = value.pattern;
        _case = value.caseSensitive;
        _examples.text = examples.join('\n');
        _segmentUnits.text = '${value.segmentUnits}';
        _loading = false;
        _hasUndo = hasUndo;
      });
    } catch (_) {
      if (mounted) {
        setState(() {
          _loading = false;
          _error = '章节设置读取失败';
        });
      }
    }
  }

  ChapterRulePreferences get _value => ChapterRulePreferences(
    pattern: _pattern.text,
    caseSensitive: _case,
    segmentUnits: int.tryParse(_segmentUnits.text) ?? 0,
    examples: _examples.text
        .split(RegExp(r'\r?\n'))
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty)
        .toSet()
        .toList(),
  );
  void _cancel() {
    _suggestEpoch++;
    _job?.cancel();
    widget.cancelSuggestion?.call();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) _cancel();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _cancel();
    _pattern.dispose();
    _examples.dispose();
    _segmentUnits.dispose();
    super.dispose();
  }

  Future<void> _saveExamples() async {
    if (_busy) return;
    try {
      final value = _value;
      value.validate();
      await widget.repository.saveChapterPreferences(widget.book.id, value);
      if (mounted) setState(() => _status = '示例与规则已保存，目录未改变。');
    } catch (e) {
      if (mounted) setState(() => _error = e.toString());
    }
  }

  void _infer() {
    try {
      final result = inferChapterPattern(_value.examples);
      setState(() {
        _pattern.text = result;
        _preview = null;
        _error = '';
        _status = '已根据示例构建正则；请先预览。';
      });
    } catch (e) {
      setState(() => _error = e.toString());
    }
  }

  Future<void> _suggest() async {
    if (widget.suggestPattern == null || _busy) return;
    final epoch = ++_suggestEpoch;
    try {
      ChapterRulePreferences(examples: _value.examples).validate();
      if (_value.examples.length < 2) throw StateError('请先填写至少两个标题示例');
      setState(() {
        _busy = true;
        _error = '';
        _status = widget.estimatePattern == null
            ? 'AI 正在根据手工示例生成规则…'
            : '正在本地估算标题示例用量…';
      });
      final examples = List<String>.unmodifiable(_value.examples);
      final estimate = await widget.estimatePattern?.call(examples);
      if (!mounted || epoch != _suggestEpoch) return;
      if (estimate != null) {
        final confirmed = await showDialog<bool>(
          context: context,
          builder: (context) => AlertDialog(
            title: const Text('确认章节辅助用量'),
            content: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('${estimate.profile.name} · ${estimate.profile.model}'),
                  Text(
                    '输入约 ${estimate.input.low}–${estimate.input.high} token；输出约 0–${estimate.outputLimit} token。',
                    key: const ValueKey('chapter-ai-estimate'),
                  ),
                  Text(
                    estimate.approximateCost == null
                        ? '未填写适用模型单价，无法估算费用。'
                        : '费用约 ${estimate.approximateCost!.display}',
                  ),
                  const Text(
                    '仅发送手工标题示例和偏好，估算包含系统提示词。采用通用文本粗估，实际用量以接口报告为准；重试和备用接口另计。规则返回后仍需检查与预览。',
                  ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context, false),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(context, true),
                child: const Text('确认并生成规则'),
              ),
            ],
          ),
        );
        if (!mounted || epoch != _suggestEpoch) return;
        if (confirmed != true) {
          setState(() => _status = '已取消 AI 辅助，未发送请求。');
          return;
        }
        setState(() => _status = 'AI 正在根据手工示例生成规则…');
      }
      final result = await widget.suggestPattern!(examples, estimate);
      if (mounted && epoch == _suggestEpoch) {
        setState(() {
          _pattern.text = result;
          _preview = null;
          _status = 'AI 建议已填入，尚未应用；请检查并预览。';
        });
      }
    } catch (e) {
      if (mounted && epoch == _suggestEpoch) {
        setState(() => _error = e.toString());
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _build() async {
    if (_busy) return;
    FocusScope.of(context).unfocus();
    final value = _value;
    try {
      value.validate();
    } catch (e) {
      setState(() => _error = e.toString());
      return;
    }
    final job = ChapterRuleJob();
    _job = job;
    setState(() {
      _busy = true;
      _error = '';
      _preview = null;
      _status = '按原文分块扫描，原目录未改变。';
      _progress = null;
    });
    try {
      final result = await job.preview(
        widget.store,
        widget.book,
        value.pattern,
        caseSensitive: value.caseSensitive,
        segmentUnits: value.segmentUnits,
        onProgress: (done, total) {
          if (mounted) {
            setState(() => _progress = total == 0 ? 1 : done / total);
          }
        },
      );
      final titles = widget.hideUnreadTitles
          ? await visibleChapterTitles(
              widget.store,
              widget.book.id,
              result.entries.take(50).toList(),
              ceiling: widget.ceiling,
              visible: widget.visible,
            )
          : <int>{};
      if (mounted) {
        setState(() {
          _preview = result;
          _visibleTitles = titles;
          _status = '预览 ${result.entries.length} 节，只展示前 50 项；确认后才应用。';
        });
      }
    } catch (e) {
      if (mounted) {
        setState(
          () => _error = e is ImportCancelled ? '已暂停预览，原目录未改变。' : e.toString(),
        );
      }
    } finally {
      _job = null;
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _apply() async {
    final preview = _preview;
    if (preview == null || _busy) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('应用章节划分？'),
        content: Text(
          '将目录替换为预览的 ${preview.entries.length} 节。原文、划线、已读和阅读位置保留；不会请求 AI。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(c, true),
            child: const Text('确认应用'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() {
      _busy = true;
      _applying = true;
      _error = '';
    });
    try {
      final value = _value;
      value.validate();
      await widget.store.transaction(() async {
        await widget.store.applyChapterPreview(preview);
        await widget.repository.saveChapterPreferences(widget.book.id, value);
      });
      if (mounted) Navigator.pop(context, true);
    } catch (e) {
      if (mounted) setState(() => _error = e.toString());
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _applying = false;
        });
      }
    }
  }

  Future<void> _undo() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('撤销上次目录更改？'),
        content: const Text('恢复上一次目录；原文、标记、已读及阅读位置保留。当前规则草稿不改变，也不会请求 AI。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('恢复目录'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() {
      _busy = true;
      _applying = true;
      _error = '';
    });
    try {
      final restored = await widget.store.undoChapterPreview(widget.book);
      if (mounted) {
        if (restored) {
          Navigator.pop(context, true);
        } else {
          setState(() => _error = '没有可撤销的目录');
        }
      }
    } catch (e) {
      if (mounted) setState(() => _error = e.toString());
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _applying = false;
        });
      }
    }
  }

  Future<void> _templates() async {
    if (_loading || _busy) return;
    setState(() => _busy = true);
    try {
      final choice = await Navigator.push<RuleTemplateChoice>(
        context,
        MaterialPageRoute(
          builder: (_) => RuleTemplatesPage(
            store: widget.store,
            kind: 'chapters',
            draft: _value.toJson(),
          ),
        ),
      );
      if (choice != null && mounted) {
        final value = choice.value.chapters;
        setState(() {
          _pattern.text = value.pattern;
          _case = value.caseSensitive;
          _examples.text = value.examples.join('\n');
          _segmentUnits.text = '${value.segmentUnits}';
          _preview = null;
          _error = '';
          _status = '模板已载入草稿，预览并应用后才改变目录。';
        });
      }
    } catch (e) {
      if (mounted) setState(() => _error = e.toString());
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_applying,
    child: PaperPage(
      appBar: AppBar(
        title: const Text('本书章节规则'),
        actions: [
          IconButton(
            tooltip: '通用章节模板',
            onPressed: _loading || _busy ? null : _templates,
            icon: const Icon(Icons.bookmarks_outlined),
          ),
          if (_hasUndo)
            IconButton(
              tooltip: '撤销上次目录更改',
              onPressed: _busy ? null : _undo,
              icon: const Icon(Icons.undo),
            ),
        ],
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              padding: const EdgeInsets.all(20),
              children: [
                const Text('TXT／Markdown 按单行标题匹配，自动忽略首尾空白。原文及所有引用坐标保持不变。'),
                const SizedBox(height: 16),
                TextField(
                  controller: _examples,
                  maxLength: 2419,
                  key: const ValueKey('chapter-examples'),
                  enabled: !_busy,
                  minLines: 3,
                  maxLines: 6,
                  decoration: const InputDecoration(
                    labelText: '标题示例：每行一个，最多 20 个',
                    hintText: '第一章 石桥\n第二章 林间',
                  ),
                ),
                Wrap(
                  spacing: 8,
                  children: [
                    OutlinedButton(
                      onPressed: _busy ? null : _infer,
                      child: const Text('根据示例构建正则'),
                    ),
                    TextButton(
                      onPressed: _busy ? null : _saveExamples,
                      child: const Text('保存标题示例'),
                    ),
                    if (widget.suggestPattern != null)
                      TextButton(
                        onPressed: _busy ? null : _suggest,
                        child: const Text('AI 辅助生成正则'),
                      ),
                  ],
                ),
                if (widget.suggestPattern != null)
                  const Text('AI 辅助只发送手工示例，会使用本书接口额度；不发送整书，结果必须先预览。'),
                const SizedBox(height: 16),
                TextField(
                  controller: _pattern,
                  maxLength: 512,
                  key: const ValueKey('chapter-pattern'),
                  enabled: !_busy,
                  minLines: 2,
                  maxLines: 5,
                  decoration: const InputDecoration(
                    labelText: '章节标题正则（最多 512 字符）',
                  ),
                  onChanged: (_) => setState(() => _preview = null),
                ),
                CheckboxListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('区分英文大小写'),
                  value: _case,
                  onChanged: _busy
                      ? null
                      : (v) => setState(() {
                          _case = v!;
                          _preview = null;
                        }),
                ),
                TextButton(
                  onPressed: _busy
                      ? null
                      : () => setState(() {
                          _pattern.text = defaultChapterPattern;
                          _case = false;
                          _preview = null;
                        }),
                  child: const Text('使用默认识别与无标题自动分段'),
                ),
                TextField(
                  key: const ValueKey('chapter-segment-units'),
                  controller: _segmentUnits,
                  enabled: !_busy,
                  keyboardType: TextInputType.number,
                  decoration: const InputDecoration(
                    labelText: '无标题时每段约多少原文单元',
                    helperText: '默认 3000，可设 1000–50000，优先在附近段落结尾划分。',
                  ),
                  onChanged: (_) => setState(() => _preview = null),
                ),
                const SizedBox(height: 12),
                const Text(
                  '只在工作 isolate 中执行正则，单批超过 2 秒即停止。超长行跳过，最多 20000 个标题；取消、错误或预览不会改变原目录。',
                ),
                const SizedBox(height: 12),
                if (_status.isNotEmpty) Text(_status),
                if (_error.isNotEmpty)
                  Text(
                    _error,
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.error,
                    ),
                  ),
                if (_busy) LinearProgressIndicator(value: _progress),
                Wrap(
                  spacing: 8,
                  children: [
                    FilledButton(
                      onPressed: _busy ? null : _build,
                      child: const Text('预览章节'),
                    ),
                    if (_busy && !_applying)
                      TextButton(onPressed: _cancel, child: const Text('暂停')),
                    if (_preview != null)
                      OutlinedButton(
                        onPressed: _busy ? null : _apply,
                        child: const Text('应用本次预览'),
                      ),
                  ],
                ),
                if (_preview != null) ...[
                  for (final e in _preview!.entries.take(50))
                    ListTile(
                      contentPadding: EdgeInsets.zero,
                      title: Text(
                        widget.hideUnreadTitles &&
                                !_visibleTitles.contains(e.start)
                            ? '未读章节'
                            : e.title,
                      ),
                      subtitle: Text('原文 [${e.start}, ${e.end})'),
                    ),
                ],
              ],
            ),
    ),
  );
}
