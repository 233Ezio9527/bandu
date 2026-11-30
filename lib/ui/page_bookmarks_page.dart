import 'package:flutter/material.dart';

import 'paper_page.dart';

import '../data/page_bookmarks.dart';
import 'reading_marks_page.dart';

class PageBookmarksPage extends StatefulWidget {
  const PageBookmarksPage({
    super.key,
    required this.repository,
    required this.bookId,
    required this.onOpen,
  });
  final PageBookmarkRepository repository;
  final int bookId;
  final ValueChanged<PageBookmark> onOpen;
  @override
  State<PageBookmarksPage> createState() => _PageBookmarksPageState();
}

class _PageBookmarksPageState extends State<PageBookmarksPage> {
  List<PageBookmark> _rows = const [];
  int _offset = 0, _token = 0;
  bool _loading = true, _next = false;
  bool _mutating = false, _writing = false;
  String? _error;
  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    if (!mounted) return;
    final token = ++_token;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final rows = await widget.repository.list(
        widget.bookId,
        offset: _offset,
        limit: 21,
      );
      if (!mounted || token != _token) return;
      if (rows.isEmpty && _offset > 0) {
        _offset = (_offset - 20).clamp(0, _offset);
        await _load();
        return;
      }
      setState(() {
        _next = rows.length > 20;
        _rows = rows.take(20).toList();
        _loading = false;
      });
    } catch (_) {
      if (mounted && token == _token) {
        setState(() {
          _loading = false;
          _error = '页书签读取失败，请重试';
        });
      }
    }
  }

  Future<void> _edit(PageBookmark mark) async {
    if (_loading || _mutating) return;
    setState(() => _mutating = true);
    try {
      final draft = await editReadingMarkDialog(
        context,
        kind: 'bookmark',
        label: mark.label,
        note: mark.note,
      );
      if (draft == null || !mounted) return;
      setState(() => _writing = true);
      await widget.repository.save(
        bookId: mark.bookId,
        kind: mark.kind,
        anchor: mark.anchor,
        label: draft.label,
        note: draft.note,
      );
      await _load();
    } catch (_) {
      if (mounted) setState(() => _error = '页书签保存失败，请重试');
    } finally {
      if (mounted) {
        setState(() {
          _mutating = false;
          _writing = false;
        });
      }
    }
  }

  Future<void> _delete(PageBookmark mark) async {
    if (_loading || _mutating) return;
    setState(() => _mutating = true);
    try {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('删除页书签？'),
          content: Text(
            mark.label.isEmpty ? '第 ${mark.page + 1} 页' : mark.label,
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('删除'),
            ),
          ],
        ),
      );
      if (confirmed != true || !mounted) return;
      setState(() => _writing = true);
      await widget.repository.delete(widget.bookId, mark.id);
      await _load();
    } catch (_) {
      if (mounted) setState(() => _error = '页书签删除失败，请重试');
    } finally {
      if (mounted) {
        setState(() {
          _mutating = false;
          _writing = false;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_mutating,
    child: PaperPage(
      appBar: AppBar(
        title: const Text('本书页书签'),
        automaticallyImplyLeading: !_mutating,
      ),
      body: SafeArea(
        child: Column(
          children: [
            if (_writing) const LinearProgressIndicator(),
            if (_error != null)
              MaterialBanner(
                content: Text(_error!),
                actions: [
                  TextButton(onPressed: _load, child: const Text('重试')),
                ],
              ),
            Expanded(
              child: _loading
                  ? const Center(child: CircularProgressIndicator())
                  : _rows.isEmpty
                  ? const Center(child: Text('还没有页书签，可在阅读页面添加'))
                  : ListView.builder(
                      itemCount: _rows.length,
                      itemBuilder: (context, i) {
                        final mark = _rows[i];
                        return ListTile(
                          leading: const Icon(Icons.bookmark_outline),
                          title: Text(
                            mark.label.isEmpty
                                ? '第 ${mark.page + 1} 页'
                                : mark.label,
                          ),
                          subtitle: Text(
                            '第 ${mark.page + 1} 页${mark.note.isEmpty ? '' : '\n${mark.note}'}',
                            maxLines: 3,
                            overflow: TextOverflow.ellipsis,
                          ),
                          onTap: _mutating ? null : () => widget.onOpen(mark),
                          trailing: PopupMenuButton<String>(
                            enabled: !_mutating,
                            tooltip: '书签操作',
                            onSelected: (value) =>
                                value == 'edit' ? _edit(mark) : _delete(mark),
                            itemBuilder: (_) => const [
                              PopupMenuItem(
                                value: 'edit',
                                child: Text('编辑名称与附注'),
                              ),
                              PopupMenuItem(value: 'delete', child: Text('删除')),
                            ],
                          ),
                        );
                      },
                    ),
            ),
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                IconButton(
                  tooltip: '上一组书签',
                  onPressed: _loading || _mutating || _offset == 0
                      ? null
                      : () {
                          _offset -= 20;
                          _load();
                        },
                  icon: const Icon(Icons.chevron_left),
                ),
                Text(
                  '${_offset + (_rows.isEmpty ? 0 : 1)}–${_offset + _rows.length}',
                ),
                IconButton(
                  tooltip: '下一组书签',
                  onPressed: _loading || _mutating || !_next
                      ? null
                      : () {
                          _offset += 20;
                          _load();
                        },
                  icon: const Icon(Icons.chevron_right),
                ),
              ],
            ),
          ],
        ),
      ),
    ),
  );
}
