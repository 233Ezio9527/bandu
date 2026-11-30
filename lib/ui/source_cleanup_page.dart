import 'dart:io';

import 'package:flutter/material.dart';

import 'paper_page.dart';

import '../data/library_files.dart';
import '../data/reader_store.dart';
import '../data/source_cleanup.dart';

const _sourceReferences = <String, String>{
  'explanations': '伴读解释与追问',
  'ideas': '个人点子与保存的引用',
  'ideaRevisions': '点子修改历史',
  'ideaRuns': '点子讨论与总结',
  'drafts': '个人草稿',
  'analysisOutputs': '章节解析结果',
  'reports': '拆书报告',
  'quotes': '已保存的摘录',
  'readingMarks': '书签与划线',
  'pageBookmarks': '页面书签',
  'chapters': '章节目录',
};

/// Opening this page reads only a single version's metadata. The file and
/// reference checks run only after the reader explicitly requests a preview.
class SourceCleanupScreen extends StatefulWidget {
  const SourceCleanupScreen({
    super.key,
    required this.store,
    required this.root,
    required this.bookId,
  });
  final ReaderStore store;
  final Directory root;
  final int bookId;

  @override
  State<SourceCleanupScreen> createState() => _SourceCleanupScreenState();
}

class _SourceCleanupScreenState extends State<SourceCleanupScreen>
    with WidgetsBindingObserver {
  late final SourceCleanup _cleanup;
  SourceCleanupEntry? _entry;
  SourceCleanupPreview? _preview;
  String? _message;
  String _operation = '', _progress = '';
  bool _busy = false, _cancelled = false, _foreground = true;
  int _generation = 0;

  bool get _interactive => mounted && _foreground && !_busy;
  bool get _stopped => !mounted || _cancelled || !_foreground;

  @override
  void initState() {
    super.initState();
    _foreground =
        WidgetsBinding.instance.lifecycleState == null ||
        WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;
    _cleanup = SourceCleanup(
      widget.store,
      widget.root,
      available: () => mounted && _foreground,
    );
    WidgetsBinding.instance.addObserver(this);
    _load();
  }

  @override
  void dispose() {
    _cancelled = true;
    _generation++;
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
          _message = '离开前台后已取消未提交的操作；清理前请重新预览。';
        }
      });
    }
  }

  Future<void> _load() async {
    final generation = ++_generation;
    setState(() {
      _busy = true;
      _operation = 'loading';
      _preview = null;
      _message = null;
    });
    try {
      final version = await widget.store.bookVersion(widget.bookId);
      if (version.isCurrent) {
        throw StateError('当前原文版本不能清理，请从逐版本占用中选择旧版。');
      }
      final page = await _cleanup.page(
        widget.bookId,
        beforeRevision: version.revision + 1,
        limit: 1,
      );
      final entry = page.entries
          .where((row) => row.bookId == widget.bookId)
          .firstOrNull;
      if (entry == null) {
        throw StateError('此旧原文版本无法核验，请刷新书籍版本后重试。');
      }
      if (mounted && generation == _generation) {
        setState(() => _entry = entry);
      }
    } on StateError catch (error) {
      if (mounted && generation == _generation) {
        setState(() {
          _entry = null;
          _message = error.message.toString();
        });
      }
    } catch (_) {
      if (mounted && generation == _generation) {
        setState(() {
          _entry = null;
          _message = '旧原文元数据读取未完成，请刷新后重试。';
        });
      }
    } finally {
      if (mounted && generation == _generation) {
        setState(() {
          _busy = false;
          _operation = '';
        });
      }
    }
  }

  void _progressChanged(String section, int done, int total) {
    if (!_stopped) {
      setState(() {
        _progress = total > 0
            ? '正在${_operation == 'commit' ? '处理' : '核验'} · $done / $total'
            : '正在${_operation == 'commit' ? '处理清理' : '核验原文件与关联记录'}…';
      });
    }
  }

  Future<void> _review() async {
    if (!_interactive || _entry == null || _entry!.removed) {
      return;
    }
    _cancelled = false;
    setState(() {
      _busy = true;
      _operation = 'preview';
      _preview = null;
      _message = null;
      _progress = '正在核验原文件与关联记录…';
    });
    try {
      final preview = await _cleanup.inspect(
        widget.bookId,
        cancelled: () => _stopped,
        onProgress: _progressChanged,
      );
      if (!_stopped) {
        setState(() => _preview = preview);
      }
    } on StateError catch (error) {
      if (mounted) {
        setState(() => _message = error.message.toString());
      }
    } catch (_) {
      if (mounted) {
        setState(() => _message = '影响预览未完成，未清理旧原文；请刷新后重试。');
      }
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _operation = '';
        });
      }
    }
  }

  String _reviewText(SourceCleanupPreview preview) => [
    '所选：第 ${preview.entry.revision} 版旧原文 · 版本 #${preview.entry.bookId}',
    '经核验可清理的独占原文件：${formatBytes(preview.exclusiveOriginalBytes)}',
    '与其他版本或书籍共用的原文件：${formatBytes(preview.sharedOriginalBytes)}',
    '数据库原文内容：${formatBytes(preview.canonicalBytes)}（逻辑字节数）',
    '',
    '以下关联记录保留，引用继续指向这个旧版：',
    for (final item in preview.references.entries)
      if (item.value > 0)
        '${_sourceReferences[item.key] ?? '关联记录'}：${item.value} 条',
    if (preview.references.values.every((value) => value == 0)) '未发现关联记录。',
    '',
    '个人点子、已保存摘录、整理稿、草稿、阅读记录、生成结果与历史用量保留。同一记录可能出现在多个类别中。',
    '此旧版将不能继续阅读、搜索、解释或重新解析；旧引用不会改指到新版。清理不会自动调用 AI。',
    '确认后清理旧版的原文内容与独占原文件、图片缓存。其他书籍仍在使用的共享原文件与缓存保留；独占原文件按实际文件长度统计，数据库文件通常不会立即缩小。身份无法核验时会拒绝清理。',
    '此操作不能撤销，建议先保存完整备份。',
  ].join('\n');

  Future<void> _commit() async {
    final preview = _preview;
    if (!_interactive || preview == null) {
      return;
    }
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text('清理第 ${preview.entry.revision} 版旧原文？'),
        content: SingleChildScrollView(child: Text(_reviewText(preview))),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('返回检查'),
          ),
          FilledButton(
            key: const ValueKey('source-cleanup-confirm'),
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('确认清理此旧版'),
          ),
        ],
      ),
    );
    if (confirmed != true || !_interactive || _preview != preview) {
      return;
    }
    _cancelled = false;
    setState(() {
      _busy = true;
      _operation = 'commit';
      _message = null;
      _progress = '正在处理旧原文清理…';
    });
    try {
      final receipt = await _cleanup.commit(
        preview,
        cancelled: () => _stopped,
        onProgress: _progressChanged,
      );
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _operation = '';
        _preview = null;
      });
      if (receipt.filesPending) {
        await showDialog<void>(
          context: context,
          builder: (dialogContext) => AlertDialog(
            title: const Text('旧原文正文已清理'),
            content: const Text(
              '原文件或图片缓存待安全重试。个人记录与历史出处已保留；这次正文清理已经提交，不会恢复为可阅读的旧版。',
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(dialogContext),
                child: const Text('知道了'),
              ),
            ],
          ),
        );
      }
      if (mounted) {
        Navigator.pop(context, true);
      }
    } on StateError catch (error) {
      if (mounted) {
        setState(() {
          _preview = null;
          _message = '${error.message}。请刷新核对旧版状态后重新预览。';
        });
      }
    } catch (_) {
      if (mounted) {
        setState(() {
          _preview = null;
          _message = '旧原文清理未完成，请刷新核对状态后重试。';
        });
      }
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _operation = '';
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_busy || _operation == 'loading',
    child: PaperPage(
      appBar: AppBar(
        title: const Text('清理旧原文'),
        automaticallyImplyLeading: !_busy || _operation == 'loading',
        actions: [
          IconButton(
            tooltip: '刷新旧版状态',
            onPressed: _interactive ? _load : null,
            icon: const Icon(Icons.refresh),
          ),
        ],
      ),
      body: Column(
        children: [
          if (_busy) const LinearProgressIndicator(),
          Expanded(
            child: ListView(
              key: const ValueKey('source-cleanup-scroll'),
              padding: const EdgeInsets.all(20),
              children: [
                const Text('仅能清理非当前原文版本。打开此页与预览影响都不会删除内容。'),
                const SizedBox(height: 12),
                if (_entry case final entry?) ...[
                  Text(
                    '第 ${entry.revision} 版旧原文 · 版本 #${entry.bookId}',
                    key: const ValueKey('source-cleanup-metadata'),
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                  Text(
                    '原文件 ${formatBytes(entry.originalBytes)} · ${entry.units} 原文单位 · ${entry.blocks} 个原文区块',
                  ),
                  if (entry.removed)
                    const Text(
                      '此旧原文已手动清理。原文单位与区块数为清理前的元数据；个人记录和历史出处仍保留，旧引用不会改指到新版。',
                      key: ValueKey('source-cleanup-removed'),
                    )
                  else
                    const Text('预览将核验原文件身份、共享关系和关联记录。共享文件仍由其他书籍使用时保留。'),
                ],
                if (_message != null)
                  Text(
                    _message!,
                    key: const ValueKey('source-cleanup-message'),
                  ),
                if (_busy && _operation != 'loading') Text(_progress),
                if (_preview case final preview?) ...[
                  const Divider(),
                  Text(
                    '本次清理影响',
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                  Text(
                    _reviewText(preview),
                    key: const ValueKey('source-cleanup-preview'),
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
            alignment: WrapAlignment.end,
            children: [
              if (_busy && _operation != 'loading')
                TextButton(
                  onPressed: _cancelled
                      ? null
                      : () {
                          setState(() {
                            _cancelled = true;
                            _preview = null;
                            _progress = '正在取消未提交的操作…';
                          });
                        },
                  child: const Text('取消本次操作'),
                )
              else ...[
                OutlinedButton(
                  key: const ValueKey('source-cleanup-review'),
                  onPressed: _interactive && _entry != null && !_entry!.removed
                      ? _review
                      : null,
                  child: const Text('预览清理影响'),
                ),
                FilledButton(
                  key: const ValueKey('source-cleanup-commit'),
                  onPressed: _interactive && _preview != null ? _commit : null,
                  child: const Text('清理此旧版'),
                ),
              ],
            ],
          ),
        ),
      ),
    ),
  );
}
