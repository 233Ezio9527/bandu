import 'package:flutter/material.dart';

import 'paper_page.dart';

import '../data/library_files.dart';
import '../data/reader_store.dart';

/// Metadata-only management must work even after the native font admission cap.
/// Selecting or deleting an unused entry never loads its BLOB into the engine.
class FontLibraryPage extends StatefulWidget {
  const FontLibraryPage({super.key, required this.store});
  final ReaderStore store;
  @override
  State<FontLibraryPage> createState() => _FontLibraryPageState();
}

class _FontLibraryPageState extends State<FontLibraryPage> {
  List<LocalFontEntry> _items = [];
  String? _message;
  bool _busy = false;
  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final items = await widget.store.localFonts();
      if (mounted) setState(() => _items = items);
    } catch (_) {
      if (mounted) setState(() => _message = '字体库读取失败');
    }
  }

  Future<void> _remove(LocalFontEntry entry) async {
    if (_busy) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('移除这个字体文件？'),
        content: Text(
          '${entry.name} · ${formatBytes(entry.size)}\n\n书籍或模板仍在使用时会阻止移除。已经加载到引擎的字体内存将在完全退出应用后释放。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('移除字体'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() => _busy = true);
    try {
      await widget.store.removeLocalFont(entry.id);
      if (mounted) setState(() => _message = '字体文件已移除；其他书籍及模板保持原设置');
      await _load();
    } on StateError catch (e) {
      if (mounted) setState(() => _message = e.message);
    } catch (_) {
      if (mounted) setState(() => _message = '移除未完成，请重试');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => PaperPage(
    appBar: AppBar(title: const Text('字体库管理')),
    body: Column(
      children: [
        const Padding(
          padding: EdgeInsets.all(16),
          child: Text('字体文件由多本书共用。此页只读取名称和大小，管理字体时不会载入字体或改变阅读排版。'),
        ),
        if (_message != null)
          Padding(padding: const EdgeInsets.all(16), child: Text(_message!)),
        if (_busy) const LinearProgressIndicator(),
        Expanded(
          child: ListView.builder(
            itemCount: _items.length,
            itemBuilder: (_, index) {
              final item = _items[index];
              return ListTile(
                title: Text(item.name),
                subtitle: Text(formatBytes(item.size)),
                trailing: IconButton(
                  tooltip: '移除 ${item.name}',
                  onPressed: _busy ? null : () => _remove(item),
                  icon: const Icon(Icons.delete_outline),
                ),
              );
            },
          ),
        ),
        if (_items.isEmpty)
          const Padding(
            padding: EdgeInsets.all(20),
            child: Text('尚未导入本地字体，可在本书阅读排版中导入。'),
          ),
      ],
    ),
  );
}
