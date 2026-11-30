import 'package:flutter/material.dart';

import 'paper_page.dart';

import '../data/reader_store.dart';
import '../data/shelf_repository.dart';

class SourceVersionChoice {
  const SourceVersionChoice(this.bookId, {this.update = false});
  final int bookId;
  final bool update;
}

class BookVersionsPage extends StatefulWidget {
  const BookVersionsPage({
    super.key,
    required this.store,
    required this.bookId,
    required this.shelf,
    this.onSelect,
    this.allowImport = true,
  });
  final ReaderStore store;
  final int bookId;
  final ShelfRepository shelf;
  final ValueChanged<int>? onSelect;
  final bool allowImport;
  @override
  State<BookVersionsPage> createState() => _BookVersionsPageState();
}

class _BookVersionsPageState extends State<BookVersionsPage> {
  List<(BookVersionInfo, ShelfBook)> _rows = [];
  final List<int?> _pages = [];
  int? _before, _current;
  bool _busy = true, _more = false, _canUpdate = false;
  String _error = '';
  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() {
      _busy = true;
      _error = '';
    });
    try {
      final info = await widget.store.bookVersion(widget.bookId);
      final versions = await widget.store.bookVersionPage(
        widget.bookId,
        beforeRevision: _before,
        limit: 21,
      );
      final rows = <(BookVersionInfo, ShelfBook)>[];
      for (final version in versions.take(20)) {
        final book = await widget.shelf.byId(version.bookId);
        if (book == null) throw StateError('原文版本已不存在');
        rows.add((version, book));
      }
      var canUpdate = false;
      try {
        await widget.store.sourceUpdateTarget(info.currentBookId);
        canUpdate = widget.allowImport;
      } on StateError {
        /* Unverified or trashed sources remain readable. */
      }
      if (mounted) {
        setState(() {
          _rows = rows;
          _more = versions.length > 20;
          _current = info.currentBookId;
          _canUpdate = canUpdate;
        });
      }
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => PaperPage(
    appBar: AppBar(title: const Text('原文版本')),
    body: SafeArea(
      child: Column(
        children: [
          const Padding(
            padding: EdgeInsets.all(16),
            child: Text(
              '旧原文长期保留。每版有各自的已读范围、划线、解释与灵感，打开旧版不会把这些记录改指到新版。更新不会自动重新解析。',
            ),
          ),
          if (_busy) const LinearProgressIndicator(),
          if (_error.isNotEmpty)
            Padding(padding: const EdgeInsets.all(12), child: Text(_error)),
          Expanded(
            child: ListView.builder(
              itemCount: _rows.length,
              itemBuilder: (_, index) {
                final (version, shelf) = _rows[index];
                return ListTile(
                  key: ValueKey('source-version-${version.bookId}'),
                  leading: Icon(
                    version.isCurrent ? Icons.menu_book : Icons.history,
                  ),
                  title: Text(
                    '第 ${version.revision} 版${version.isCurrent ? ' · 当前版本' : ' · 保留的旧原文'}',
                  ),
                  subtitle: Text(
                    '${shelf.book.kind.toUpperCase()} · ${shelf.book.units} 原文单位${version.created.isEmpty ? '' : '\n${version.created}'}',
                  ),
                  trailing: const Icon(Icons.chevron_right),
                  enabled:
                      !_busy &&
                      (widget.onSelect != null ||
                          !shelf.trashed && shelf.book.state == 'ready'),
                  onTap: () {
                    final select = widget.onSelect;
                    if (select != null) {
                      select(version.bookId);
                    } else {
                      Navigator.pop(
                        context,
                        SourceVersionChoice(version.bookId),
                      );
                    }
                  },
                );
              },
            ),
          ),
          Padding(
            padding: const EdgeInsets.all(8),
            child: Wrap(
              spacing: 8,
              runSpacing: 8,
              alignment: WrapAlignment.center,
              children: [
                TextButton(
                  onPressed: _busy || _pages.isEmpty
                      ? null
                      : () {
                          _before = _pages.removeLast();
                          _load();
                        },
                  child: const Text('上一组'),
                ),
                TextButton(
                  onPressed: _busy || !_more || _rows.isEmpty
                      ? null
                      : () {
                          _pages.add(_before);
                          _before = _rows.last.$1.revision;
                          _load();
                        },
                  child: const Text('下一组'),
                ),
                if (widget.allowImport)
                  FilledButton.icon(
                    key: const ValueKey('source-version-import'),
                    onPressed: _busy || !_canUpdate || _current == null
                        ? null
                        : () => Navigator.pop(
                            context,
                            SourceVersionChoice(_current!, update: true),
                          ),
                    icon: const Icon(Icons.upload_file),
                    label: const Text('选择文件更新原书'),
                  ),
              ],
            ),
          ),
        ],
      ),
    ),
  );
}
