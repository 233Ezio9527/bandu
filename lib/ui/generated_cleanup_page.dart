import 'package:flutter/material.dart';

import 'paper_page.dart';

import '../data/cleanup_references.dart';
import '../data/generated_cleanup.dart';
import '../data/generated_cleanup_commit.dart';
import '../data/library_files.dart';
import '../data/reader_store.dart';

const _kinds = <String, String>{
  'explanation': '伴读解释',
  'idea_run': '点子讨论与总结',
  'analysis_output': '章节解析',
  'report_version': '拆书报告',
};

const _references = <String, String>{
  'aiHistory': '后续解释或追问',
  'ideas': '个人点子',
  'ideaRevisions': '点子修改历史',
  'ideaSnapshots': '点子讨论与总结快照',
  'drafts': '个人草稿',
  'summaryEdits': '手动整理稿',
  'analysisReuses': '复用此结果的解析记录',
  'reportInputs': '使用此解析的报告部分',
  'reportAncestors': '依赖此部分的上层报告',
};

/// Only metadata is shown here: opening or reviewing this screen never reads
/// generated bodies and never clears anything without a separate confirmation.
class GeneratedCleanupScreen extends StatefulWidget {
  const GeneratedCleanupScreen({
    super.key,
    required this.store,
    required this.bookId,
  });
  final ReaderStore store;
  final int bookId;

  @override
  State<GeneratedCleanupScreen> createState() => _GeneratedCleanupScreenState();
}

class _GeneratedCleanupScreenState extends State<GeneratedCleanupScreen>
    with WidgetsBindingObserver {
  late final GeneratedCleanup _cleanup;
  final _selected = <String, GeneratedCleanupEntry>{};
  final _cursors = <int?>[null];
  GeneratedCleanupPage? _page;
  GeneratedCleanupPreview? _preview;
  String _kind = 'explanation';
  String? _message;
  String _progress = '';
  int _number = 0, _loadGeneration = 0;
  bool _loading = false, _working = false, _committing = false;
  bool _cancelled = false, _foreground = true;

  bool get _interactive => !_loading && !_working && _foreground;
  bool get _stopped => !mounted || _cancelled || !_foreground;

  @override
  void initState() {
    super.initState();
    _cleanup = GeneratedCleanup(widget.store);
    _foreground =
        WidgetsBinding.instance.lifecycleState == null ||
        WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;
    WidgetsBinding.instance.addObserver(this);
    _load(0);
  }

  @override
  void dispose() {
    _cancelled = true;
    _loadGeneration++;
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final foreground = state == AppLifecycleState.resumed;
    if (!foreground) {
      _cancelled = true;
    }
    if (mounted) {
      setState(() {
        _foreground = foreground;
        if (!foreground) {
          _preview = null;
          _message = '离开前台后已取消未提交的清理；继续操作前请重新预览。';
        }
      });
    }
  }

  Future<void> _load(int number) async {
    final generation = ++_loadGeneration;
    final kind = _kind;
    setState(() => _loading = true);
    try {
      final result = await _cleanup.page(
        widget.bookId,
        kind,
        beforeId: _cursors[number],
        limit: 20,
      );
      if (mounted && generation == _loadGeneration) {
        setState(() {
          _page = result;
          _number = number;
        });
      }
    } catch (_) {
      if (mounted && generation == _loadGeneration) {
        setState(() => _message = '列表读取未完成，请刷新后重试。');
      }
    } finally {
      if (mounted && generation == _loadGeneration) {
        setState(() => _loading = false);
      }
    }
  }

  void _switchKind(String kind) {
    if (!_interactive || kind == _kind) {
      return;
    }
    setState(() {
      _kind = kind;
      _cursors
        ..clear()
        ..add(null);
      _page = null;
      _preview = null;
      _number = 0;
    });
    _load(0);
  }

  void _toggle(GeneratedCleanupEntry entry, bool selected) {
    if (!_interactive) {
      return;
    }
    if (selected && _selected.length >= 200) {
      setState(() => _message = '每次最多选择 200 项，请分批清理。');
      return;
    }
    setState(() {
      if (selected) {
        _selected[entry.key] = entry;
      } else {
        _selected.remove(entry.key);
      }
      _preview = null;
      _message = null;
    });
  }

  Future<void> _review() async {
    if (!_interactive || _selected.isEmpty) {
      return;
    }
    _cancelled = false;
    setState(() {
      _working = true;
      _preview = null;
      _message = null;
      _progress = '正在核验所选结果…';
    });
    try {
      final snapshots = <GeneratedCleanupSnapshot>[];
      for (final entry in _selected.values) {
        snapshots.add(
          await _cleanup.inspect(
            widget.bookId,
            entry.kind,
            entry.id,
            cancelled: () => _stopped,
          ),
        );
      }
      final result = await CleanupReferenceScanner(_cleanup).scan(
        snapshots,
        cancelled: () => _stopped,
        onProgress: (section, records) {
          if (!_stopped) {
            setState(() {
              _progress =
                  '正在核验${_references[section] ?? '关联记录'} · 已检查 $records 条';
            });
          }
        },
      );
      if (!_stopped) {
        setState(() => _preview = result);
      }
    } on StateError catch (error) {
      if (mounted) {
        setState(() => _message = error.message.toString());
      }
    } catch (_) {
      if (mounted) {
        setState(() => _message = '影响预览未完成，未清理任何结果；请刷新后重试。');
      }
    } finally {
      if (mounted) {
        setState(() => _working = false);
      }
    }
  }

  String _reviewText(GeneratedCleanupPreview preview) {
    final selectedKinds = <String, int>{};
    for (final row in preview.selection) {
      selectedKinds.update(row.entry.kind, (n) => n + 1, ifAbsent: () => 1);
    }
    final lines = <String>[
      '所选 ${preview.selection.length} 项，生成内容 ${formatBytes(preview.payloadBytes)}。',
      for (final item in selectedKinds.entries)
        '${_kinds[item.key]}：${item.value} 项',
      '',
      '关联记录（同一记录可能出现在多类中）：',
      for (final item in preview.references.entries)
        if (item.value > 0)
          '${_references[item.key] ?? '关联记录'}：${item.value} 条',
      if (preview.references.values.every((value) => value == 0)) '未发现直接关联记录。',
      '',
      '个人点子、已保存的摘录、手动整理稿、草稿、原文和历史用量保留。',
      '清理的完整生成正文将不可查看或继续作为对话上下文；依赖的解析或报告可能需要手动重新生成，不会自动调用 AI。',
      '这里是清除内容的逻辑字节数，数据库文件通常不会立即缩小。此操作不能撤销，可先导出完整备份。',
    ];
    return lines.join('\n');
  }

  Future<void> _commit() async {
    final preview = _preview;
    if (!_interactive || preview == null) {
      return;
    }
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('确认清理所选生成内容？'),
        content: SingleChildScrollView(child: Text(_reviewText(preview))),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('返回检查'),
          ),
          FilledButton(
            key: const ValueKey('generated-cleanup-confirm'),
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('确认清理这批内容'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted || !_foreground || _preview != preview) {
      return;
    }
    _cancelled = false;
    setState(() {
      _working = true;
      _committing = true;
      _message = null;
      _progress = '正在清理，尚未提交…';
    });
    try {
      await GeneratedCleanupCommitter(
        _cleanup,
        available: () => mounted && _foreground,
      ).commit(
        preview,
        cancelled: () => _stopped,
        onProgress: (done, total) {
          if (mounted) {
            setState(() => _progress = '已处理 $done / $total 项，尚未提交…');
          }
        },
      );
      if (mounted) {
        Navigator.pop(context, true);
      }
    } on StateError catch (error) {
      if (mounted) {
        setState(() {
          _preview = null;
          _message = '${error.message}。本批清理未提交，请重新预览。';
        });
      }
    } catch (_) {
      if (mounted) {
        setState(() {
          _preview = null;
          _message = '本批清理未完成，请刷新核对后重试。';
        });
      }
    } finally {
      if (mounted) {
        setState(() {
          _working = false;
          _committing = false;
        });
      }
    }
  }

  String _date(String raw) {
    final value = DateTime.tryParse(raw)?.toLocal();
    if (value == null) {
      return '时间未知';
    }
    String two(int n) => n.toString().padLeft(2, '0');
    return '${value.year}-${two(value.month)}-${two(value.day)} ${two(value.hour)}:${two(value.minute)}';
  }

  String _status(GeneratedCleanupEntry entry) {
    if (entry.removed) {
      return '正文已清理';
    }
    return switch (entry.status) {
      'complete' => '已完成',
      'running' || 'queued' => '生成中',
      'paused' => '已暂停',
      'failed' => '未完成',
      'stale' => '需要重新核验',
      _ => '其他状态',
    };
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_working,
    child: PaperPage(
      appBar: AppBar(
        title: const Text('清理生成内容'),
        automaticallyImplyLeading: !_working,
        actions: [
          IconButton(
            tooltip: '刷新并清空选择',
            onPressed: _interactive
                ? () {
                    setState(() {
                      _selected.clear();
                      _preview = null;
                      _message = null;
                    });
                    _load(_number);
                  }
                : null,
            icon: const Icon(Icons.refresh),
          ),
        ],
      ),
      body: Column(
        children: [
          if (_loading || _working) const LinearProgressIndicator(),
          Expanded(
            child: ListView(
              key: const ValueKey('generated-cleanup-scroll'),
              padding: const EdgeInsets.all(16),
              children: [
                const Text('仅列出本原文版本的生成记录，不展示正文。打开此页、切换类别和预览影响都不会删除内容。'),
                const SizedBox(height: 12),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    for (final kind in _kinds.entries)
                      ChoiceChip(
                        key: ValueKey('generated-kind-${kind.key}'),
                        label: Text(kind.value),
                        selected: _kind == kind.key,
                        onSelected: _interactive
                            ? (_) => _switchKind(kind.key)
                            : null,
                      ),
                  ],
                ),
                const SizedBox(height: 8),
                if (_message != null)
                  Text(
                    _message!,
                    key: const ValueKey('generated-cleanup-message'),
                  ),
                if (_working) Text(_progress),
                if (_page case final page?) ...[
                  if (page.entries.isEmpty)
                    const Padding(
                      padding: EdgeInsets.symmetric(vertical: 24),
                      child: Text('此类别暂无生成记录。'),
                    ),
                  for (final row in page.entries)
                    CheckboxListTile(
                      key: ValueKey('generated-row-${row.key}'),
                      contentPadding: EdgeInsets.zero,
                      title: Text('记录 #${row.id} · ${_status(row)}'),
                      subtitle: Text(
                        '${_date(row.created)}\n生成内容 ${formatBytes(row.payloadBytes)}',
                      ),
                      isThreeLine: true,
                      value: _selected.containsKey(row.key),
                      onChanged:
                          _interactive &&
                              !row.removed &&
                              row.payloadBytes > 0 &&
                              ![
                                'running',
                                'queued',
                                'invalid',
                              ].contains(row.status)
                          ? (selected) => _toggle(row, selected ?? false)
                          : null,
                    ),
                  Wrap(
                    alignment: WrapAlignment.center,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      IconButton(
                        tooltip: '上一页生成记录',
                        onPressed: _interactive && _number > 0
                            ? () => _load(_number - 1)
                            : null,
                        icon: const Icon(Icons.chevron_left),
                      ),
                      Text('第 ${_number + 1} 页 · 每页最多 20 项'),
                      IconButton(
                        tooltip: '下一页生成记录',
                        onPressed: _interactive && page.hasMore
                            ? () {
                                if (_cursors.length == _number + 1) {
                                  _cursors.add(page.entries.last.id);
                                }
                                _load(_number + 1);
                              }
                            : null,
                        icon: const Icon(Icons.chevron_right),
                      ),
                    ],
                  ),
                ],
                if (_preview case final preview?) ...[
                  const Divider(),
                  Text(
                    '本批清理影响',
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                  Text(
                    _reviewText(preview),
                    key: const ValueKey('generated-cleanup-preview'),
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
      bottomNavigationBar: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Wrap(
            spacing: 8,
            runSpacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            alignment: WrapAlignment.end,
            children: [
              Text('已选 ${_selected.length} / 200 项'),
              if (_working)
                TextButton(
                  onPressed: _cancelled
                      ? null
                      : () {
                          setState(() {
                            _cancelled = true;
                            _preview = null;
                            _progress = _committing ? '正在取消未提交的清理…' : '正在取消预览…';
                          });
                        },
                  child: const Text('取消本次操作'),
                )
              else ...[
                OutlinedButton(
                  key: const ValueKey('generated-cleanup-review'),
                  onPressed: _interactive && _selected.isNotEmpty
                      ? _review
                      : null,
                  child: const Text('预览影响'),
                ),
                FilledButton(
                  key: const ValueKey('generated-cleanup-commit'),
                  onPressed: _interactive && _preview != null ? _commit : null,
                  child: const Text('清理这批内容'),
                ),
              ],
            ],
          ),
        ),
      ),
    ),
  );
}
