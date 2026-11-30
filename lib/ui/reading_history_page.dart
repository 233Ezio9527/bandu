import 'package:flutter/material.dart';

import 'paper_page.dart';

import '../data/reader_store.dart';

class ReadingHistoryPage extends StatefulWidget {
  const ReadingHistoryPage({
    super.key,
    required this.store,
    required this.onOpen,
    this.bookId,
  });
  final ReaderStore store;
  final int? bookId;
  final void Function(ReadingVisit) onOpen;
  @override
  State<ReadingHistoryPage> createState() => _ReadingHistoryPageState();
}

class _ReadingHistoryPageState extends State<ReadingHistoryPage> {
  List<ReadingVisit> _items = [];
  final _previous = <int?>[];
  int? _before;
  bool _loading = true, _clearing = false;
  late bool _thisBook = widget.bookId != null;
  String? _error;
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
      final items = await widget.store.readingVisits(
        bookId: _thisBook ? widget.bookId : null,
        before: _before,
      );
      if (mounted) setState(() => _items = items);
    } catch (_) {
      if (mounted) setState(() => _error = '阅读历史读取失败');
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _clear() async {
    final yes = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(_thisBook ? '清空本书阅读历史？' : '清空全部阅读历史？'),
        content: const Text('仅删除访问位置记录；阅读进度、实际已读范围、书签、笔记和 AI 解释保留。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('清空历史'),
          ),
        ],
      ),
    );
    if (yes != true || !mounted) return;
    setState(() => _clearing = true);
    try {
      if (_thisBook) {
        await widget.store.clearReadingVisits(widget.bookId!);
      } else {
        await widget.store.clearAllReadingVisits();
      }
      if (mounted) {
        _previous.clear();
        _before = null;
        await _load();
      }
    } catch (_) {
      if (mounted) setState(() => _error = '历史清空失败，请重试');
    } finally {
      if (mounted) setState(() => _clearing = false);
    }
  }

  @override
  Widget build(BuildContext context) => PaperPage(
    appBar: AppBar(
      title: const Text('阅读历史'),
      actions: [
        IconButton(
          tooltip: '清空阅读历史',
          onPressed: _loading || _clearing ? null : _clear,
          icon: const Icon(Icons.delete_sweep_outlined),
        ),
      ],
    ),
    body: SafeArea(
      child: Column(
        children: [
          if (widget.bookId != null)
            SwitchListTile(
              title: const Text('只看本书'),
              value: _thisBook,
              onChanged: _loading || _clearing
                  ? null
                  : (value) {
                      _thisBook = value;
                      _before = null;
                      _previous.clear();
                      _load();
                    },
            ),
          const Padding(
            padding: EdgeInsets.all(12),
            child: Text('选择一条记录可回到当时的位置。跳过的章节仍按未读处理。'),
          ),
          if (_error != null)
            TextButton(
              onPressed: _clearing ? null : _load,
              child: Text('$_error · 重试'),
            ),
          Expanded(
            child: _loading
                ? const Center(child: CircularProgressIndicator())
                : _items.isEmpty
                ? const Center(child: Text('这一页还没有阅读历史'))
                : ListView.builder(
                    itemCount: _items.length,
                    itemBuilder: (context, index) {
                      final row = _items[index];
                      final fraction = row.units == 0
                          ? 0
                          : (row.position / row.units * 100).clamp(0, 100);
                      final time = DateTime.tryParse(row.updated)?.toLocal();
                      final previous = index == 0
                          ? null
                          : DateTime.tryParse(_items[index - 1].updated)
                                ?.toLocal();
                      final firstOnDay =
                          index == 0 || !DateUtils.isSameDay(time, previous);
                      final hour = time == null
                          ? '—'
                          : '${time.hour.toString().padLeft(2, '0')}:${time.minute.toString().padLeft(2, '0')}';
                      return Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          if (firstOnDay)
                            Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 20,
                              ),
                              child: PaperSectionTitle(
                                time == null
                                    ? '日期未知'
                                    : '${time.year} 年 ${time.month} 月 ${time.day} 日',
                              ),
                            ),
                          ListTile(
                            leading: Text(
                              hour,
                              style: Theme.of(context).textTheme.labelLarge,
                            ),
                            title: Text(
                              row.title,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                            ),
                            subtitle: Text(
                              ['comic', 'pdf'].contains(row.kind)
                                  ? '第 ${row.position + 1} / ${row.units} 页'
                                  : row.units == 0 && row.chapterOrdinal != null
                                  ? '图片章节 ${row.chapterOrdinal! + 1}'
                                  : '位置 ${fraction.toStringAsFixed(1)}%',
                            ),

                            trailing: const Icon(Icons.chevron_right),
                            onTap: _clearing ? null : () => widget.onOpen(row),
                          ),
                          const Divider(indent: 72, endIndent: 20),
                        ],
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
                  onPressed: _loading || _clearing || _previous.isEmpty
                      ? null
                      : () {
                          _before = _previous.removeLast();
                          _load();
                        },
                  child: const Text('较新记录'),
                ),
                Text('每页最多 20 条 · 第 ${_previous.length + 1} 页'),
                TextButton(
                  onPressed: _loading || _clearing || _items.length < 20
                      ? null
                      : () {
                          _previous.add(_before);
                          _before = _items.last.id;
                          _load();
                        },
                  child: const Text('较早记录'),
                ),
              ],
            ),
          ),
        ],
      ),
    ),
  );
}
