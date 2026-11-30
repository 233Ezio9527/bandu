import 'package:flutter/material.dart';

import '../ai/models.dart';
import '../ai/repository.dart';
import '../ai/templates.dart';
import '../data/shelf_repository.dart';

import 'dart:io';

import 'template_field_dialog.dart';
import 'reader_stationery.dart';

class CompanionTemplatesPage extends StatefulWidget {
  const CompanionTemplatesPage({
    super.key,
    required this.repository,
    required this.bookId,
    required this.value,
  });
  final AiRepository repository;
  final int bookId;
  final CompanionSettings value;
  @override
  State<CompanionTemplatesPage> createState() => _CompanionTemplatesPageState();
}

class _CompanionTemplatesPageState extends State<CompanionTemplatesPage>
    with WidgetsBindingObserver {
  late final _templates = CompanionTemplateRepository(widget.repository);
  Map<String, CompanionTemplateEntry> _items = {};
  CompanionTemplateEntry? _snapshot;
  Set<TemplateField> _fields = Set.of(templateAiFields);
  bool _foreground = true;
  final _name = TextEditingController(), _query = TextEditingController();
  final _selected = <int, String>{};
  List<ShelfBook> _books = [];
  int _page = 0, _total = 0;
  bool _busy = false;
  String _message = '';
  int _loadToken = 0;
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _load();
  }

  Future<void> _load() async {
    final token = ++_loadToken, page = _page, query = _query.text;
    try {
      final list = await _templates.entries();
      final snapshot = await _templates.capture(
        '当前书籍偏好',
        widget.bookId,
        widget.value,
      );
      final books = await ShelfRepository(
        widget.repository.store,
        Directory.systemTemp,
      ).page(query: query, page: page);
      if (mounted && token == _loadToken) {
        setState(() {
          _items = {for (final entry in list) entry.name: entry};
          _snapshot = snapshot;
          _books = books.books
              .where((b) => b.book.id != widget.bookId)
              .toList();
          _total = books.total;
        });
      }
    } catch (_) {
      if (mounted) setState(() => _message = '读取模板或书籍失败');
    }
  }

  Future<void> _task(Future<void> Function() action) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await action();
      await _load();
    } catch (error) {
      if (mounted) {
        setState(
          () => _message = error is FormatException
              ? error.message.toString()
              : error is StateError
              ? error.message.toString()
              : '操作未完成，请检查模板与目标书。',
        );
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(_message)));
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<bool> _confirm(String title, String message, String action) async =>
      await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text(title),
          content: Text(message),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: Text(action),
            ),
          ],
        ),
      ) ??
      false;
  Future<void> _save() async {
    final snapshot = _snapshot;
    if (snapshot == null) return;
    final name = _name.text.trim();
    if (_items.containsKey(name) &&
        !await _confirm('覆盖同名模板？', '将用本页进入时的伴读偏好覆盖“$name”。', '覆盖模板')) {
      return;
    }
    if (!mounted) return;
    final fields = await showTemplateFieldSelection(
      context,
      snapshot,
      initial: _fields,
      title: '保存模板：选择可覆盖字段',
      confirmLabel: '保存模板',
    );
    if (fields == null || !mounted) return;
    _fields = fields;
    await _task(() async {
      await _templates.saveEntry(snapshot.copyWith(name: name, fields: fields));
      if (mounted) setState(() => _message = '模板已保存；以后修改本书不会改变模板');
    });
  }

  Future<void> _copy() async {
    final snapshot = _snapshot;
    if (snapshot == null) return;
    final fields = await showTemplateFieldSelection(
      context,
      snapshot,
      initial: _fields,
      title: '复制到 ${_selected.values.join('、')}',
      confirmLabel: '确认复制',
    );
    if (fields == null || !mounted) return;
    _fields = fields;
    await _task(() async {
      final count = await _templates.applyTo(
        _selected.keys.toList(),
        snapshot,
        fields: fields,
        canCommit: () => mounted && _foreground,
      );
      if (mounted) {
        setState(() {
          _selected.clear();
          _message = '已复制到 $count 本书，不会请求 AI';
        });
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(_message)));
      }
    });
  }

  Future<void> _apply(CompanionTemplateEntry entry) async {
    final fields = await showTemplateFieldSelection(
      context,
      entry,
      title: '应用“${entry.name}”',
      confirmLabel: '确认应用',
    );
    if (fields == null || !mounted) return;
    await _task(() async {
      final storedFields = fields
          .where((f) => f.isReading || f == TemplateField.analysisMode)
          .toSet();
      if (storedFields.isNotEmpty) {
        await _templates.applyTo(
          [widget.bookId],
          entry,
          fields: storedFields,
          canCommit: () => mounted && _foreground,
        );
      }
      if (mounted) Navigator.pop(context, entry.applyAi(widget.value, fields));
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _foreground = state == AppLifecycleState.resumed;
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _name.dispose();
    _query.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('伴读模板与复制')),
    body: Align(
      alignment: Alignment.topCenter,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 720),
        child: ListView(
          padding: const EdgeInsets.fromLTRB(24, 8, 24, 32),
          children: [
            const ReadingSectionTitle('保存当前偏好'),
            const Text('可选择排版与伴读偏好。应用模板后，排版、字号和解析方式立即保存；伴读设置返回上一级保存。'),
            const SizedBox(height: 12),
            Text(
              '新书默认：${_items.values.where((e) => e.isDefault).firstOrNull?.name ?? '未设置'}',
              key: const ValueKey('template-default-label'),
            ),
            if (_items.values.any((e) => e.isDefault))
              TextButton(
                key: const ValueKey('template-clear-default'),
                onPressed: _busy
                    ? null
                    : () => _task(() => _templates.setDefault(null)),
                child: const Text('取消新书默认模板'),
              ),
            if (_busy) const LinearProgressIndicator(),
            if (_message.isNotEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 12),
                child: Text(_message),
              ),
            TextField(
              key: const ValueKey('template-name'),
              controller: _name,
              maxLength: 40,
              decoration: const InputDecoration(labelText: '模板名称'),
            ),
            FilledButton(
              onPressed: _busy ? null : _save,
              child: const Text('将当前偏好保存为模板'),
            ),
            const SizedBox(height: 20),
            if (_items.isNotEmpty) const ReadingSectionTitle('已存模板'),
            for (final item in _items.entries)
              DecoratedBox(
                decoration: BoxDecoration(
                  border: Border(
                    bottom: BorderSide(color: Theme.of(context).dividerColor),
                  ),
                ),
                child: ListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text(item.key),
                  subtitle: Text(
                    [
                      if (item.value.isDefault) '新书默认模板',
                      item.value.fields.map((f) => f.label).join('、'),
                      if (item.value.ai.prompt.isNotEmpty) item.value.ai.prompt,
                    ].join('\n'),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                  onTap: _busy ? null : () => _apply(item.value),
                  trailing: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      IconButton(
                        key: ValueKey('template-default-${item.key}'),
                        tooltip: item.value.isDefault ? '取消新书默认' : '设为新书默认',
                        onPressed: _busy
                            ? null
                            : () => _task(
                                () => _templates.setDefault(
                                  item.value.isDefault ? null : item.key,
                                ),
                              ),
                        icon: Icon(
                          item.value.isDefault ? Icons.star : Icons.star_border,
                        ),
                      ),
                      IconButton(
                        tooltip: '删除模板',
                        onPressed: _busy
                            ? null
                            : () async {
                                if (await _confirm(
                                  '删除模板？',
                                  '只删除“${item.key}”模板，已应用到书籍的设置保留。',
                                  '删除模板',
                                )) {
                                  await _task(
                                    () => _templates.delete(item.key),
                                  );
                                }
                              },
                        icon: const Icon(Icons.delete_outline),
                      ),
                    ],
                  ),
                ),
              ),
            const ReadingSectionTitle('复制到其他书'),
            const Text(
              '可跨页选择，最多 20 本。每本书保留自己的接口、防剧透设置、已读权限、进度和历史记录。复制不会产生接口用量。',
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(
                  child: TextField(
                    key: const ValueKey('template-target-search'),
                    controller: _query,
                    maxLength: 200,
                    decoration: const InputDecoration(
                      labelText: '查找目标书名',
                      counterText: '',
                    ),
                    onSubmitted: (_) {
                      _page = 0;
                      _load();
                    },
                  ),
                ),
                IconButton(
                  tooltip: '查找目标书',
                  onPressed: () {
                    _page = 0;
                    _load();
                  },
                  icon: const Icon(Icons.search),
                ),
              ],
            ),
            for (final book in _books)
              CheckboxListTile(
                key: ValueKey('template-target-${book.book.id}'),
                title: Text(book.book.title),
                value: _selected.containsKey(book.book.id),
                onChanged: _busy
                    ? null
                    : (v) => setState(() {
                        if (v == true && _selected.length < 20) {
                          _selected[book.book.id] = book.book.title;
                        } else if (v != true) {
                          _selected.remove(book.book.id);
                        }
                      }),
              ),
            Wrap(
              spacing: 12,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                TextButton(
                  onPressed: _page == 0 || _busy
                      ? null
                      : () {
                          _page--;
                          _load();
                        },
                  child: const Text('上一页'),
                ),
                Text('第 ${_page + 1} 页 · 共 $_total 本'),
                TextButton(
                  onPressed: (_page + 1) * 24 >= _total || _busy
                      ? null
                      : () {
                          _page++;
                          _load();
                        },
                  child: const Text('下一页'),
                ),
              ],
            ),
            FilledButton(
              onPressed: _busy || _selected.isEmpty ? null : _copy,
              child: Text('复制当前偏好到所选 ${_selected.length} 本书'),
            ),
          ],
        ),
      ),
    ),
  );
}
