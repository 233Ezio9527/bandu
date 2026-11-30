import 'package:flutter/material.dart';

import 'paper_page.dart';

import '../core/epub_source.dart';
import '../data/chapter_rules.dart';
import '../data/reader_store.dart';
import '../data/chapter_visibility.dart';
import '../core/read_scope.dart';

class ChapterEditorPage extends StatefulWidget {
  const ChapterEditorPage({
    super.key,
    required this.store,
    required this.book,
    required this.splitOffset,
    this.hideUnreadTitles = false,
    this.ceiling = 0,
    this.visible = const [],
  });
  final ReaderStore store;
  final BookEntry book;
  final int splitOffset;
  final bool hideUnreadTitles;
  final int ceiling;
  final List<SourceRange> visible;
  @override
  State<ChapterEditorPage> createState() => _ChapterEditorPageState();
}

class _ChapterEditorPageState extends State<ChapterEditorPage> {
  List<ChapterEntry> _entries = const [];
  Set<int> _visibleTitles = {}, _mergeOrdinals = {};
  bool _hasNextPage = false;
  int _after = -1;
  final _pages = <int>[];
  bool _busy = true, _changed = false, _undo = false;
  String _error = '';
  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    if (!mounted) return;
    setState(() => _busy = true);
    try {
      final rows = await widget.store.chapters(
        widget.book.id,
        after: _after,
        limit: 101,
      );
      final entries = rows.take(100).toList();
      final undo = await widget.store.hasChapterUndo(widget.book.id);
      final titles = widget.hideUnreadTitles
          ? await visibleChapterTitles(
              widget.store,
              widget.book.id,
              entries,
              ceiling: widget.ceiling,
              visible: widget.visible,
            )
          : <int>{};
      if (mounted) {
        setState(() {
          _entries = entries;
          _hasNextPage = rows.length > 100;
          _mergeOrdinals = {
            for (var i = 0; i < entries.length; i++)
              if (i + 1 < rows.length) entries[i].ordinal,
          };
          _visibleTitles = titles;
          _undo = undo;
          _error = '';
        });
      }
    } catch (error) {
      if (mounted) setState(() => _error = '$error');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<String?> _title(String heading, String initial) => showDialog<String>(
    context: context,
    builder: (_) => _ChapterTitleDialog(heading, initial),
  );

  Future<bool> _confirm(String title, String content) async =>
      await showDialog<bool>(
        context: context,
        builder: (c) => AlertDialog(
          scrollable: true,
          title: Text(title),
          content: Text(content),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(c, false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(c, true),
              child: const Text('确认'),
            ),
          ],
        ),
      ) ==
      true;

  Future<void> _edit(Future<void> Function() action) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = '';
    });
    try {
      await action();
      _changed = true;
      await _load();
    } catch (error) {
      if (mounted) setState(() => _error = '$error');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _action(ChapterEntry entry, String action) async {
    if (_busy) return;
    if (action == 'rename') {
      if (widget.hideUnreadTitles && !_visibleTitles.contains(entry.start)) {
        setState(() => _error = '本章标题已隐藏，请阅读后修改，或在本书阅读排版中关闭隐藏。');
        return;
      }
      final title = await _title('修改章节标题', entry.title);
      if (title != null && mounted) {
        await _edit(
          () => widget.store.renameChapter(widget.book, entry, title),
        );
      }
    } else if (action == 'split') {
      final title = await _title('以正文选定位置开始下一章', '新章节');
      if (title != null && mounted) {
        await _edit(
          () => widget.store.splitChapter(
            widget.book,
            entry,
            widget.splitOffset,
            title,
          ),
        );
      }
    } else if (action == 'merge') {
      if (await _confirm('与下一章合并？', '保留本章标题，将下一章并入。可撤销最近一次目录更改。') && mounted) {
        await _edit(
          () => widget.store.mergeChapterWithNext(widget.book, entry),
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) => PopScope<bool>(
    canPop: !_busy,
    child: PaperPage(
      appBar: AppBar(
        title: const Text('手动编辑目录'),
        leading: IconButton(
          tooltip: '返回阅读',
          onPressed: _busy ? null : () => Navigator.pop(context, _changed),
          icon: const Icon(Icons.arrow_back),
        ),
        actions: [
          TextButton(
            onPressed: !_busy && _undo
                ? () async {
                    if (await _confirm(
                          '撤销上次目录更改？',
                          '恢复上一次目录，保留原文、划线、已读范围和阅读位置。',
                        ) &&
                        mounted) {
                      await _edit(() async {
                        await widget.store.undoChapterPreview(widget.book);
                      });
                    }
                  }
                : null,
            child: const Text('撤销上次'),
          ),
        ],
      ),
      body: Column(
        children: [
          const Padding(
            padding: EdgeInsets.all(16),
            child: Text(
              '可修改标题、合并相邻章节。拆分时，先在正文选择下一章起点，再打开此页。目录更改不会请求 AI；旧解析保留并标为过期，补充解析需手动触发。',
            ),
          ),
          if (_busy) const LinearProgressIndicator(),
          if (_error.isNotEmpty)
            Padding(padding: const EdgeInsets.all(12), child: Text(_error)),
          Expanded(
            child: ListView.builder(
              itemCount: _entries.length,
              itemBuilder: (context, i) {
                final entry = _entries[i];
                return ListTile(
                  title: Text(
                    widget.hideUnreadTitles &&
                            !_visibleTitles.contains(entry.start)
                        ? '未读章节'
                        : entry.title,
                  ),
                  subtitle: Text('第 ${entry.ordinal + 1} 节'),
                  trailing: PopupMenuButton<String>(
                    tooltip: '编辑第 ${entry.ordinal + 1} 节',
                    enabled: !_busy,
                    onSelected: (action) => _action(entry, action),
                    itemBuilder: (_) => [
                      const PopupMenuItem(value: 'rename', child: Text('修改标题')),
                      if (widget.splitOffset > entry.start &&
                          widget.splitOffset < entry.end)
                        const PopupMenuItem(
                          value: 'split',
                          child: Text('在选定位置拆分'),
                        ),
                      if (_mergeOrdinals.contains(entry.ordinal))
                        const PopupMenuItem(
                          value: 'merge',
                          child: Text('与下一章合并'),
                        ),
                    ],
                  ),
                );
              },
            ),
          ),
          SafeArea(
            top: false,
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                TextButton(
                  onPressed: !_busy && _pages.isNotEmpty
                      ? () {
                          _after = _pages.removeLast();
                          _load();
                        }
                      : null,
                  child: const Text('上一批'),
                ),
                Text('第 ${_pages.length + 1} 批'),
                TextButton(
                  onPressed: !_busy && _hasNextPage
                      ? () {
                          _pages.add(_after);
                          _after = _entries.last.ordinal;
                          _load();
                        }
                      : null,
                  child: const Text('下一批'),
                ),
              ],
            ),
          ),
        ],
      ),
    ),
  );
}

class _ChapterTitleDialog extends StatefulWidget {
  const _ChapterTitleDialog(this.heading, this.initial);
  final String heading, initial;
  @override
  State<_ChapterTitleDialog> createState() => _ChapterTitleDialogState();
}

class _ChapterTitleDialogState extends State<_ChapterTitleDialog> {
  late final _input = TextEditingController(text: widget.initial);
  @override
  void dispose() {
    _input.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    scrollable: true,
    title: Text(widget.heading),
    content: SizedBox(
      width: 420,
      child: TextField(
        controller: _input,
        autofocus: true,
        maxLength: 512,
        decoration: const InputDecoration(labelText: '章节标题'),
        onSubmitted: (value) => Navigator.pop(context, value),
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('取消'),
      ),
      FilledButton(
        onPressed: () => Navigator.pop(context, _input.text),
        child: const Text('保存'),
      ),
    ],
  );
}
