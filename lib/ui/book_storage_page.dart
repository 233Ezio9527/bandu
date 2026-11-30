import 'dart:io';

import 'package:flutter/material.dart';

import 'paper_page.dart';

import '../data/book_storage.dart';
import '../data/library_files.dart';
import '../data/reader_store.dart';
import '../data/shelf_repository.dart';
import 'font_library_page.dart';
import 'book_versions_page.dart';
import 'generated_cleanup_page.dart';
import 'source_cleanup_page.dart';

class BookStoragePage extends StatefulWidget {
  const BookStoragePage({super.key, required this.store, required this.root});
  final ReaderStore store;
  final Directory root;
  @override
  State<BookStoragePage> createState() => _BookStoragePageState();
}

class _BookStoragePageState extends State<BookStoragePage> {
  final _query = TextEditingController();
  ShelfPage? _page;
  int _number = 0, _generation = 0;
  bool _trash = false, _busy = false;
  String? _error;
  @override
  void initState() {
    super.initState();
    _load(0);
  }

  @override
  void dispose() {
    _query.dispose();
    super.dispose();
  }

  Future<void> _load(int number) async {
    final generation = ++_generation;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final result = await ShelfRepository(
        widget.store,
        widget.root,
      ).page(query: _query.text, trash: _trash, page: number);
      if (mounted && generation == _generation) {
        setState(() {
          _page = result;
          _number = number;
        });
      }
    } catch (_) {
      if (mounted && generation == _generation) {
        setState(() => _error = '读取失败，请重试');
      }
    } finally {
      if (mounted && generation == _generation) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => PaperPage(
    appBar: AppBar(
      title: const Text('逐书存储与缓存'),
      actions: [
        IconButton(
          tooltip: '字体库管理',
          icon: const Icon(Icons.font_download_outlined),
          onPressed: () => Navigator.push<void>(
            context,
            MaterialPageRoute(
              builder: (_) => FontLibraryPage(store: widget.store),
            ),
          ),
        ),
      ],
    ),
    body: Column(
      children: [
        Padding(
          padding: const EdgeInsets.all(16),
          child: TextField(
            controller: _query,
            maxLength: 200,
            decoration: InputDecoration(
              labelText: '查找书名',
              suffixIcon: IconButton(
                tooltip: '查找',
                onPressed: _busy ? null : () => _load(0),
                icon: const Icon(Icons.search),
              ),
            ),
            onSubmitted: (_) => _load(0),
          ),
        ),
        SwitchListTile(
          title: const Text('查看回收站中的书'),
          value: _trash,
          onChanged: _busy
              ? null
              : (value) {
                  setState(() => _trash = value);
                  _load(0);
                },
        ),
        if (_busy) const LinearProgressIndicator(),
        if (_error != null) Text(_error!),
        Expanded(
          child: ListView.builder(
            itemCount: _page?.books.length ?? 0,
            itemBuilder: (context, index) {
              final book = _page!.books[index];
              return ListTile(
                title: Text(book.book.title),
                subtitle: Text(
                  '${book.book.kind} · ${book.trashed ? '回收站' : '书架'}',
                ),
                trailing: const Icon(Icons.chevron_right),
                onTap: _busy
                    ? null
                    : () => Navigator.push<void>(
                        context,
                        MaterialPageRoute(
                          builder: (_) => BookStorageDetailPage(
                            storage: BookStorage(widget.store, widget.root),
                            bookId: book.book.id,
                          ),
                        ),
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
              IconButton(
                tooltip: '上一页书籍',
                onPressed: _busy || _number == 0
                    ? null
                    : () => _load(_number - 1),
                icon: const Icon(Icons.chevron_left),
              ),
              Text('第 ${_number + 1} 页 · 共 ${_page?.total ?? 0} 本'),
              IconButton(
                tooltip: '下一页书籍',
                onPressed:
                    _busy || _page == null || (_number + 1) * 24 >= _page!.total
                    ? null
                    : () => _load(_number + 1),
                icon: const Icon(Icons.chevron_right),
              ),
            ],
          ),
        ),
      ],
    ),
  );
}

class BookStorageDetailPage extends StatefulWidget {
  const BookStorageDetailPage({
    super.key,
    required this.storage,
    required this.bookId,
    this.sourceOnly = false,
  });
  final BookStorage storage;
  final int bookId;
  final bool sourceOnly;
  @override
  State<BookStorageDetailPage> createState() => _BookStorageDetailPageState();
}

class _BookStorageDetailPageState extends State<BookStorageDetailPage> {
  BookStorageUsage? _usage;
  FamilyStorageUsage? _family;
  BookVersionInfo? _sourceVersion;
  bool _sourceRemoved = false;
  String? _message;
  bool _busy = false, _measuring = false;
  int _generation = 0, _done = 0, _total = 0;
  @override
  void initState() {
    super.initState();
    _refresh();
  }

  Future<void> _refresh({bool preserveMessage = false}) async {
    final generation = ++_generation;
    setState(() {
      _busy = true;
      _measuring = true;
      _done = 0;
      _total = 0;
      if (!preserveMessage) _message = null;
    });
    try {
      final result = await widget.storage.usage(widget.bookId);
      final sourceVersion = await widget.storage.store.bookVersion(
        widget.bookId,
      );
      final sourceRemoved = await widget.storage.store.sourceRemoved(
        widget.bookId,
      );
      FamilyStorageUsage? family;
      if (!widget.sourceOnly) {
        final versions = await widget.storage.store.bookVersionPage(
          widget.bookId,
          limit: 2,
        );
        if (versions.length > 1) {
          family = await widget.storage.familyUsage(
            widget.bookId,
            cancelled: () => !mounted || generation != _generation,
            onProgress: (done, total) {
              if (mounted && generation == _generation) {
                setState(() {
                  _done = done;
                  _total = total;
                });
              }
            },
          );
        }
      }
      if (mounted && generation == _generation) {
        setState(() {
          _usage = result;
          _family = family;
          _sourceVersion = sourceVersion;
          _sourceRemoved = sourceRemoved;
        });
      }
    } catch (_) {
      if (mounted && generation == _generation) {
        setState(() => _message = '统计未完成，请检查文件权限后刷新');
      }
    } finally {
      if (mounted && generation == _generation) {
        setState(() {
          _busy = false;
          _measuring = false;
        });
      }
    }
  }

  @override
  void dispose() {
    _generation++;
    super.dispose();
  }

  void _cancelMeasure() {
    _generation++;
    setState(() {
      _busy = false;
      _measuring = false;
      _message = '统计已取消，原文与记录保留。';
    });
  }

  Future<void> _versions() async {
    await Navigator.push<void>(
      context,
      MaterialPageRoute(
        builder: (_) => BookVersionsPage(
          store: widget.storage.store,
          bookId: widget.bookId,
          shelf: ShelfRepository(widget.storage.store, widget.storage.root),
          allowImport: false,
          onSelect: (id) => Navigator.push<void>(
            context,
            MaterialPageRoute(
              builder: (_) => BookStorageDetailPage(
                storage: widget.storage,
                bookId: id,
                sourceOnly: true,
              ),
            ),
          ),
        ),
      ),
    );
    if (mounted) await _refresh();
  }

  Future<void> _clean() async {
    if (_busy || _usage == null) return;
    setState(() => _busy = true);
    try {
      final preview = await widget.storage.previewCache(widget.bookId);
      if (!mounted) return;
      final confirm = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('清理可重新生成的图片缓存？'),
          content: SingleChildScrollView(
            child: Text(
              '${preview.files} 个文件，${formatBytes(preview.bytes)}。\n\n关联书籍：\n${preview.affected.take(10).join('\n')}${preview.affected.length > 10 ? '\n以及其他关联书籍' : ''}\n\n下次查看图片时会从原文件重新解码。清理后原文、收录图片、阅读记录、点子和 AI 结果保留；原文件缺失时应先找回原文件。',
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: preview.files == 0
                  ? null
                  : () => Navigator.pop(context, true),
              child: const Text('确认清理缓存'),
            ),
          ],
        ),
      );
      if (confirm != true) return;
      final bytes = await widget.storage.clearCache(preview);
      if (mounted) setState(() => _message = '已清理 ${formatBytes(bytes)} 图片缓存');
    } on StateError catch (e) {
      if (mounted) setState(() => _message = e.message);
    } catch (_) {
      if (mounted) setState(() => _message = '清理未完成，已删除的缓存可在阅读时重新生成');
    } finally {
      if (mounted) {
        setState(() => _busy = false);
        await _refresh(preserveMessage: true);
      }
    }
  }

  Widget _row(String title, int bytes) => ListTile(
    contentPadding: EdgeInsets.zero,
    title: Text(title),
    trailing: Text(formatBytes(bytes)),
  );

  Future<void> _generated() async {
    final changed = await Navigator.push<bool>(
      context,
      MaterialPageRoute(
        builder: (_) => GeneratedCleanupScreen(
          store: widget.storage.store,
          bookId: widget.bookId,
        ),
      ),
    );
    if (mounted && changed == true) {
      setState(() => _message = '所选生成内容已清理；个人记录保留。数据库文件通常不会立即缩小。');
      await _refresh(preserveMessage: true);
    }
  }

  Future<void> _source() async {
    if (_busy || _sourceVersion?.isCurrent != false || _sourceRemoved) {
      return;
    }
    final changed = await Navigator.push<bool>(
      context,
      MaterialPageRoute(
        builder: (_) => SourceCleanupScreen(
          store: widget.storage.store,
          root: widget.storage.root,
          bookId: widget.bookId,
        ),
      ),
    );
    if (mounted && changed == true) {
      setState(() => _message = '此旧原文已清理，个人记录与旧版出处保留。数据库文件通常不会立即缩小。');
      await _refresh(preserveMessage: true);
    }
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_busy || _measuring,
    child: PaperPage(
      appBar: AppBar(
        title: const Text('本书存储详情'),
        automaticallyImplyLeading: !_busy || _measuring,
      ),
      body: Column(
        children: [
          if (_busy) const LinearProgressIndicator(),
          if (_measuring)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      _total == 0 ? '正在统计存储…' : '已统计 $_done / $_total 个原文版本',
                    ),
                  ),
                  TextButton(
                    onPressed: _cancelMeasure,
                    child: const Text('停止统计'),
                  ),
                ],
              ),
            ),
          if (_message != null)
            ConstrainedBox(
              constraints: BoxConstraints(
                maxHeight: MediaQuery.sizeOf(context).height * .25,
              ),
              child: SingleChildScrollView(
                padding: const EdgeInsets.all(16),
                child: SelectableText(
                  _message!,
                  key: const ValueKey('book-storage-message'),
                ),
              ),
            ),
          Expanded(
            child: ListView(
              padding: const EdgeInsets.all(20),
              children: [
                if (_usage case final usage?) ...[
                  Text(
                    usage.book.book.title,
                    style: Theme.of(context).textTheme.titleLarge,
                  ),
                  if (usage.book.trashed) const Text('本书仍在回收站中；统计不会恢复或永久删除它。'),
                  if (_sourceVersion case final version?)
                    Text(
                      '第 ${version.revision} 版 · ${version.isCurrent ? '当前原文版本' : '旧原文版本'}',
                    ),
                  if (_sourceRemoved)
                    const Text(
                      '此旧原文已手动清理。书籍元数据、个人记录与历史出处仍保留；旧引用不会改指到新版。',
                      key: ValueKey('book-storage-source-removed'),
                    ),
                  const SizedBox(height: 12),
                  if (_family case final family?) ...[
                    Text(
                      '全书合计 · ${family.versions} 个原文版本',
                      key: const ValueKey('family-storage-heading'),
                      style: Theme.of(context).textTheme.titleMedium,
                    ),
                    const Text('本书各版本之间共用的原文件与封面只计一次；其他书也在引用的文件另列。字体为全库共用资源。'),
                    _row('全书各版本独占文件', family.exclusiveFiles),
                    _row('与其他书共用的文件', family.sharedFiles),
                    _row('全书引用的共用字体', family.sharedFontBytes),
                    _row('各版本图片缓存合计', family.cacheBytes),
                    if (family.unavailable > 0)
                      Text('${family.unavailable} 个不同文件不可统计，可能缺失或位于书库外。'),
                    const Text('各版本数据库内容合计（不含 SQLite 页空间与索引）：'),
                    for (final entry in family.contentBytes.entries)
                      _row(entry.key, entry.value),
                    TextButton.icon(
                      key: const ValueKey('family-version-breakdown'),
                      onPressed: _busy ? null : _versions,
                      icon: const Icon(Icons.history),
                      label: const Text('逐版本占用与缓存'),
                    ),
                    const Divider(),
                    Text(
                      _sourceVersion?.isCurrent == false
                          ? '此旧原文版本的占用'
                          : '当前原文版本的占用',
                      style: TextStyle(fontWeight: FontWeight.w500),
                    ),
                  ],
                  if (widget.sourceOnly) const Text('仅统计此原文版本；其他版本与历史保留。'),
                  const Text('独占与共用文件按磁盘文件长度统计；共用文件和字体不能按本书独立释放。'),
                  _row(
                    widget.sourceOnly || _family != null
                        ? '此版本独占的原文件与封面'
                        : '本书独占的原文件与封面',
                    usage.exclusiveFiles,
                  ),
                  _row(
                    widget.sourceOnly || _family != null
                        ? '此版本引用的共用文件与封面'
                        : '多书共用的原文件与封面',
                    usage.sharedFiles,
                  ),
                  _row('本书引用的共用字体', usage.sharedFontBytes),
                  _row('可重新生成的图片缓存', usage.cache.bytes),
                  if (usage.unavailable > 0)
                    Text('${usage.unavailable} 个文件不可统计，可能缺失或位于书库外。'),
                  const Divider(),
                  const Text(
                    '下列为数据库中的 UTF-8 文字和资源内容字节数，不包含 SQLite 索引、页空间、整数字段及全局数据；删除内容后数据库文件通常不会立即缩小。',
                  ),
                  for (final entry in usage.contentBytes.entries)
                    _row(entry.key, entry.value),
                  const Divider(),
                  FilledButton.icon(
                    onPressed: _busy || usage.cache.files == 0 ? null : _clean,
                    icon: const Icon(Icons.cleaning_services_outlined),
                    label: Text(_family == null ? '预览图片缓存清理' : '预览当前版本图片缓存清理'),
                  ),
                  const SizedBox(height: 8),
                  OutlinedButton.icon(
                    key: const ValueKey('book-storage-generated-cleanup'),
                    onPressed: _busy ? null : _generated,
                    icon: const Icon(Icons.delete_sweep_outlined),
                    label: const Text('选择清理生成内容'),
                  ),
                  if (_sourceVersion?.isCurrent == false &&
                      !_sourceRemoved) ...[
                    const SizedBox(height: 8),
                    OutlinedButton.icon(
                      key: const ValueKey('book-storage-source-cleanup'),
                      onPressed: _busy ? null : _source,
                      icon: const Icon(Icons.auto_delete_outlined),
                      label: const Text('预览旧原文清理'),
                    ),
                  ],
                ],
                TextButton.icon(
                  onPressed: _busy ? null : _refresh,
                  icon: const Icon(Icons.refresh),
                  label: const Text('刷新本书占用'),
                ),
              ],
            ),
          ),
        ],
      ),
    ),
  );
}
