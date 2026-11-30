import 'package:flutter/material.dart';

import '../core/epub_source.dart';
import '../core/epub_navigation.dart';
import '../data/reader_store.dart';
import '../data/chapter_visibility.dart';
import '../core/read_scope.dart';

class ChapterSheet extends StatefulWidget {
  const ChapterSheet({
    super.key,
    required this.store,
    required this.bookId,
    this.hideUnreadTitles = false,
    this.ceiling = 0,
    this.visible = const [],
  });
  final ReaderStore store;
  final int bookId;
  final bool hideUnreadTitles;
  final int ceiling;
  final List<SourceRange> visible;
  @override
  State<ChapterSheet> createState() => _ChapterSheetState();
}

class _ChapterSheetState extends State<ChapterSheet> {
  final _entries = <ChapterEntry>[];
  final _navigation = <EpubNavNode>[];
  bool _initialized = false, _publisher = false, _hasPublisher = false;
  final _visibleTitles = <int>{};
  bool _busy = false;
  bool _more = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    if (_busy || !_more) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      if (!_initialized) {
        final page = await widget.store.epubNavigationPage(widget.bookId);
        _initialized = true;
        _hasPublisher = page.isNotEmpty;
        _publisher = _hasPublisher;
      }
      if (_publisher) {
        final page = await widget.store.epubNavigationPage(
          widget.bookId,
          after: _navigation.isEmpty ? -1 : _navigation.last.entry.ordinal,
        );
        final titles = widget.hideUnreadTitles
            ? await visibleChapterTitles(
                widget.store,
                widget.bookId,
                [
                  for (final node in page)
                    if (node.offset != null)
                      ChapterEntry('', '', node.offset!, node.offset! + 1),
                ],
                ceiling: widget.ceiling,
                visible: widget.visible,
              )
            : <int>{};
        if (mounted) {
          setState(() {
            _navigation.addAll(page);
            _visibleTitles.addAll(titles);
            _more = page.length == 100;
          });
        }
        return;
      }
      final page = await widget.store.chapters(
        widget.bookId,
        after: _entries.isEmpty ? -1 : _entries.last.ordinal,
      );
      final titles = widget.hideUnreadTitles
          ? await visibleChapterTitles(
              widget.store,
              widget.bookId,
              page,
              ceiling: widget.ceiling,
              visible: widget.visible,
            )
          : <int>{};
      if (mounted) {
        setState(() {
          _entries.addAll(page);
          _visibleTitles.addAll(titles);
          _more = page.length == 100;
        });
      }
    } catch (error) {
      if (mounted) setState(() => _error = error.toString());
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => SafeArea(
    child: Column(
      children: [
        ListTile(
          contentPadding: const EdgeInsets.symmetric(
            horizontal: 20,
            vertical: 6,
          ),
          title: const Text(
            '章节目录',
            style: TextStyle(fontFamily: 'SimSun', fontSize: 24),
          ),
          leading: const Icon(Icons.format_list_bulleted_outlined),
          trailing: IconButton(
            tooltip: '关闭目录',
            onPressed: () => Navigator.pop(context),
            icon: const Icon(Icons.close),
          ),
        ),
        if (_hasPublisher)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
            child: SegmentedButton<bool>(
              segments: const [
                ButtonSegment(value: true, label: Text('原书目录')),
                ButtonSegment(value: false, label: Text('阅读章节')),
              ],
              selected: {_publisher},
              onSelectionChanged: _busy
                  ? null
                  : (value) {
                      setState(() {
                        _publisher = value.single;
                        _entries.clear();
                        _navigation.clear();
                        _visibleTitles.clear();
                        _more = true;
                      });
                      _load();
                    },
            ),
          ),
        const Divider(height: 1),
        Expanded(
          child: ListView.builder(
            itemCount: (_publisher ? _navigation.length : _entries.length) + 1,
            itemBuilder: (context, i) {
              if (i == (_publisher ? _navigation.length : _entries.length)) {
                if (_busy) {
                  return const Padding(
                    padding: EdgeInsets.all(24),
                    child: Center(child: CircularProgressIndicator()),
                  );
                }
                if (_error != null) {
                  return TextButton(
                    onPressed: _load,
                    child: Text('重试：$_error'),
                  );
                }
                if (_more) {
                  return TextButton(
                    onPressed: _load,
                    child: const Text('加载更多章节'),
                  );
                }
                return Padding(
                  padding: const EdgeInsets.all(24),
                  child: Text(
                    (_publisher ? _navigation.isEmpty : _entries.isEmpty)
                        ? '这本书暂时没有章节目录'
                        : '已显示全部章节',
                    textAlign: TextAlign.center,
                  ),
                );
              }
              if (_publisher) {
                final node = _navigation[i], e = node.entry;
                final hidden =
                    widget.hideUnreadTitles &&
                    !_visibleTitles.contains(node.offset);
                return Padding(
                  padding: EdgeInsets.only(
                    left: (e.depth * 16).clamp(0, 96).toDouble(),
                  ),
                  child: ListTile(
                    key: ValueKey('epub-nav-${e.ordinal}'),
                    title: Text(hidden ? '未读章节' : e.title),
                    leading: Icon(
                      node.hasChildren
                          ? Icons.folder_outlined
                          : Icons.article_outlined,
                    ),
                    subtitle: e.target == null
                        ? const Text('目录分组')
                        : node.offset == null
                        ? const Text('书内位置尚未收录')
                        : null,
                    onTap: e.target == null
                        ? null
                        : () => Navigator.pop(context, e.target),
                  ),
                );
              }
              final entry = _entries[i];
              return ListTile(
                contentPadding: const EdgeInsets.symmetric(horizontal: 22),
                leading: SizedBox(
                  width: 40,
                  child: Text(
                    '${entry.ordinal + 1}'.padLeft(2, '0'),
                    style: Theme.of(context).textTheme.labelLarge?.copyWith(
                      color: Theme.of(context).colorScheme.primary,
                    ),
                  ),
                ),
                title: Text(
                  widget.hideUnreadTitles &&
                          !_visibleTitles.contains(entry.start)
                      ? '未读章节'
                      : entry.title,
                ),
                trailing: const Icon(Icons.chevron_right, size: 16),
                onTap: () => Navigator.pop(context, entry),
              );
            },
          ),
        ),
      ],
    ),
  );
}
