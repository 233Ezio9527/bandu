import 'dart:convert';
import 'dart:async';

import 'package:flutter/material.dart';

import 'paper_page.dart';
import 'package:drift/drift.dart' show Variable;

import '../ideas/attachment.dart';
import '../ideas/attachment_access.dart';
import '../core/text_blocks.dart';
import '../data/reader_store.dart';
import 'idea_preview.dart';
import 'ai_markdown.dart';

class IdeaContextEditor extends StatefulWidget {
  const IdeaContextEditor({
    super.key,
    required this.bookId,
    required this.access,
    required this.attachments,
    this.onRemove,
    this.legacy,
    this.onRemoveLegacy,
    this.onAdd,
    this.onOpen,
    this.onSource,
    this.showSourceAction = true,
    this.enabled = true,
  });
  final int bookId;
  final IdeaAttachmentAccess access;
  final List<IdeaAttachment> attachments;
  final IdeaLegacyContext? legacy;
  final ValueChanged<String>? onRemove;
  final VoidCallback? onRemoveLegacy, onAdd;
  final ValueChanged<IdeaAttachment>? onOpen;
  final Future<void> Function(SourceSelection)? onSource;
  final bool showSourceAction;
  final bool enabled;
  @override
  State<IdeaContextEditor> createState() => _IdeaContextEditorState();
}

class _IdeaContextEditorState extends State<IdeaContextEditor>
    with WidgetsBindingObserver {
  final _shown = <String>{}, _expanded = <String>{};
  Map<String, String?> _warnings = {};
  int _token = 0;
  bool _checking = false;
  Timer? _scopeTimer;
  Object? _observedScope;
  bool _foreground = true;
  String get _identity => jsonEncode([
    widget.bookId,
    widget.legacy?.explanationId,
    widget.legacy?.excerpt,
    widget.attachments.map((a) => a.toJson()).toList(),
  ]);
  @override
  void initState() {
    super.initState();
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    _foreground = lifecycle == null || lifecycle == AppLifecycleState.resumed;
    WidgetsBinding.instance.addObserver(this);
    _observedScope = widget.access.scopeRevision?.call();
    _scopeTimer = Timer.periodic(const Duration(milliseconds: 300), (_) {
      if (!_foreground) return;
      final scope = widget.access.scopeRevision?.call();
      if (scope != _observedScope) {
        _observedScope = scope;
        _check();
      }
    });
    _check();
  }

  @override
  void didUpdateWidget(IdeaContextEditor oldWidget) {
    super.didUpdateWidget(oldWidget);
    final old = jsonEncode([
      oldWidget.bookId,
      oldWidget.legacy?.explanationId,
      oldWidget.legacy?.excerpt,
      oldWidget.attachments.map((a) => a.toJson()).toList(),
    ]);
    if (old != _identity || oldWidget.access != widget.access) _check();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _foreground = state == AppLifecycleState.resumed;
    if (state == AppLifecycleState.resumed) {
      _check();
    } else if (mounted) {
      _token++;
      setState(() {
        _shown.clear();
        _warnings = {};
      });
    }
  }

  Future<void> _check() async {
    final token = ++_token;
    if (!_foreground) return;
    bool live() => mounted && token == _token;
    final legacy = widget.legacy;
    if (widget.attachments.isEmpty && legacy?.explanationId == null) {
      setState(() {
        _checking = false;
        _warnings = {};
        _shown.clear();
      });
      return;
    }
    setState(() {
      _checking = true;
      _shown.clear();
      _warnings = {};
    });
    final warnings = <String, String?>{};
    try {
      final settings = await widget.access.ai.settings(widget.bookId);
      if (!live()) return;
      for (final item in widget.attachments) {
        warnings[item.key] = await widget.access.warning(
          item,
          settings,
          cancelled: () => !live(),
        );
        if (!live()) return;
      }
      if (legacy?.explanationId != null) {
        try {
          final origin = await widget.access.ai.byId(legacy!.explanationId!);
          if (!live()) return;
          if (origin == null || origin.source.bookId != widget.bookId) {
            throw StateError('旧解释出处已不存在');
          }
          await widget.access.checkExplanation(
            origin,
            settings,
            cancelled: () => !live(),
          );
          warnings['legacy'] = null;
        } catch (error) {
          warnings['legacy'] = error is StateError
              ? error.message
              : '旧解释出处无法核验';
        }
      }
    } catch (_) {
      for (final item in widget.attachments) {
        warnings[item.key] = '上下文出处无法核验';
      }
      warnings['legacy'] = '旧解释出处无法核验';
    }
    if (live()) {
      setState(() {
        _warnings = warnings;
        _checking = false;
      });
    }
  }

  Future<void> _openSource(IdeaAttachment item) async {
    if (widget.onOpen != null) {
      widget.onOpen!(item);
      return;
    }
    try {
      final settings = await widget.access.ai.settings(item.bookId);
      await widget.access.check(item, settings);
      final book = await widget.access.ai.store
          .customSelect(
            'SELECT title FROM books WHERE id=?',
            variables: [Variable(item.bookId)],
          )
          .getSingleOrNull();
      final title = book?.read<String>('title') ?? '书籍 #${item.bookId}';
      final sources = <SourceSelection>[
        if (item.end > item.start)
          await widget.access.ai.store.selection(
            item.bookId,
            item.start,
            item.end,
          ),
      ];
      if (item.explanationId != null) {
        final origin = await widget.access.ai.byId(item.explanationId!);
        if (origin == null) throw StateError('解释出处已不存在');
        sources.addAll(
          settings.strict
              ? await widget.access.ai.provenanceFor(origin)
              : origin.recallSources,
        );
      }
      if (!mounted) return;
      await Navigator.push<void>(
        context,
        MaterialPageRoute(
          builder: (_) => PaperPage(
            appBar: AppBar(title: const Text('上下文出处')),
            body: ListView.builder(
              padding: const EdgeInsets.all(20),
              itemCount: sources.length + 1,
              itemBuilder: (context, index) {
                if (index == 0) {
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        title,
                        style: Theme.of(context).textTheme.titleMedium,
                      ),
                      if (item.explanationId != null)
                        Text('来自 AI 解释 #${item.explanationId}，解读可能有误。'),
                      const Text('快照保留添加时的内容。跳转前会重新检查权限和出处。'),
                      ExpansionTile(
                        title: const Text('来源校验详情'),
                        children: [
                          SelectableText('来源 SHA-256：${item.sourceHash}'),
                          Text(
                            '书籍 #${item.bookId}；UTF-16 [${item.start}, ${item.end})',
                          ),
                          Text(
                            '过滤版本：${item.filterVersion.isEmpty ? '未应用过滤' : item.filterVersion}',
                          ),
                        ],
                      ),
                      IdeaContextEditor(
                        bookId: item.bookId,
                        access: widget.access,
                        attachments: [item],
                        showSourceAction: false,
                      ),
                    ],
                  );
                }
                final ref = sources[index - 1];
                return ListTile(
                  title: Text('出处 $index · 原文位置 ${ref.start}–${ref.end}'),
                  subtitle: Text(title),
                  trailing: widget.onSource == null
                      ? null
                      : TextButton(
                          onPressed: () async {
                            try {
                              final policy = await widget.access.ai.settings(
                                item.bookId,
                              );
                              await widget.access.check(item, policy);
                              if (ref.bookId != item.bookId) {
                                throw StateError('出处所属书不匹配');
                              }
                              if (policy.strict) {
                                await widget.access.checkSource(ref, policy);
                              }
                              await widget.onSource!(ref);
                            } catch (error) {
                              if (context.mounted) {
                                ScaffoldMessenger.of(context).showSnackBar(
                                  SnackBar(
                                    content: Text(
                                      error is StateError
                                          ? error.message
                                          : '出处暂时无法打开',
                                    ),
                                  ),
                                );
                              }
                            }
                          },
                          child: const Text('回到原文'),
                        ),
                );
              },
            ),
          ),
        ),
      );
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(error is StateError ? error.message : '出处暂时无法打开'),
          ),
        );
      }
    }
  }

  Widget _card(
    String key,
    String label,
    String text,
    VoidCallback? remove, {
    VoidCallback? open,
    bool ai = false,
  }) {
    final checked = _warnings.containsKey(key), warning = _warnings[key];
    final visible = checked && (warning == null || _shown.contains(key));
    final full = _expanded.contains(key),
        preview = full ? text : ideaPreview(text);
    return Card(
      key: ValueKey('idea-context-$key'),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(child: Text(label)),
                if (remove != null)
                  IconButton(
                    tooltip: '移除这项上下文',
                    onPressed: widget.enabled ? remove : null,
                    icon: const Icon(Icons.close, size: 18),
                  ),
              ],
            ),
            if (visible)
              (ai ? AiMarkdown(data: preview) : SelectableText(preview))
            else
              Text(
                checked
                    ? (warning?.contains('默认折叠') == true
                          ? warning!
                          : '$warning；旧片段默认折叠。')
                    : '正在核验出处…',
              ),
            Wrap(
              children: [
                if (checked && warning != null && !_shown.contains(key))
                  TextButton(
                    onPressed: () => setState(() => _shown.add(key)),
                    child: const Text('查看旧片段 · 仅本地查看'),
                  ),
                if (visible && preview != text)
                  TextButton(
                    onPressed: () => setState(() => _expanded.add(key)),
                    child: const Text('展开完整片段'),
                  ),
                if (open != null)
                  TextButton(
                    onPressed: visible ? open : null,
                    child: const Text('查看出处'),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      const Text('附带上下文', style: TextStyle(fontWeight: FontWeight.w600)),
      Text(
        '${widget.attachments.length + (widget.legacy?.explanationId == null ? 0 : 1)} / 8 项 · '
        '${widget.attachments.fold<int>(widget.legacy?.excerpt.length ?? 0, (sum, item) => sum + item.text.length)} / 24000 字符',
      ),
      const Text('原文与 AI 解读分别保留。移除只影响后续讨论，旧版本与已生成的讨论仍保留当时快照。'),
      if (widget.legacy?.explanationId != null)
        _card(
          'legacy',
          'AI 解读片段',
          widget.legacy!.excerpt,
          widget.onRemoveLegacy,
          ai: true,
          open: widget.showSourceAction
              ? () async {
                  try {
                    final origin = await widget.access.ai.byId(
                      widget.legacy!.explanationId!,
                    );
                    if (origin == null) throw StateError('解释出处已不存在');
                    final policy = await widget.access.ai.store.filterPolicy(
                      widget.bookId,
                    );
                    if (!mounted) return;
                    await _openSource(
                      IdeaAttachment.ai(
                        origin,
                        widget.legacy!.excerpt,
                        filterVersion: policy.version,
                      ),
                    );
                  } catch (_) {
                    if (context.mounted) {
                      ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(content: Text('旧解释出处无法打开')),
                      );
                    }
                  }
                }
              : null,
        ),
      for (final item in widget.attachments)
        _card(
          item.key,
          item.kind == 'original' ? '原文片段' : 'AI 解读片段',
          item.text,
          widget.onRemove == null ? null : () => widget.onRemove!(item.key),
          open: widget.showSourceAction ? () => _openSource(item) : null,
          ai: item.kind == 'ai',
        ),
      Wrap(
        children: [
          if (widget.onAdd != null)
            TextButton.icon(
              onPressed: widget.enabled ? widget.onAdd : null,
              icon: const Icon(Icons.attach_file, size: 18),
              label: const Text('附带原文或 AI 片段'),
            ),
          if (widget.attachments.isNotEmpty ||
              widget.legacy?.explanationId != null)
            TextButton(
              onPressed: _checking ? null : _check,
              child: const Text('重新核验出处 · 不调用 AI'),
            ),
        ],
      ),
    ],
  );
  @override
  void dispose() {
    _token++;
    _scopeTimer?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }
}
