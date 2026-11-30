import 'package:flutter/material.dart';

import 'paper_page.dart';

import '../core/text_blocks.dart';
import '../data/reader_store.dart';
import 'copy_text.dart';

String readingMarkName(String kind) => switch (kind) {
  'bookmark' => '书签',
  'note' => '笔记',
  _ => '划线',
};

class ReadingMarkDraft {
  const ReadingMarkDraft(this.label, this.note);
  final String label, note;
}

Future<ReadingMarkDraft?> editReadingMarkDialog(
  BuildContext context, {
  required String kind,
  String label = '',
  String note = '',
}) => showDialog<ReadingMarkDraft>(
  context: context,
  builder: (_) => _MarkEditor(kind: kind, label: label, note: note),
);

class _MarkEditor extends StatefulWidget {
  const _MarkEditor({
    required this.kind,
    required this.label,
    required this.note,
  });
  final String kind, label, note;
  @override
  State<_MarkEditor> createState() => _MarkEditorState();
}

class _MarkEditorState extends State<_MarkEditor> {
  late final _label = TextEditingController(text: widget.label);
  late final _note = TextEditingController(text: widget.note);
  String? _error;
  @override
  void dispose() {
    _label.dispose();
    _note.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text('${readingMarkName(widget.kind)}内容'),
    content: SizedBox(
      width: 480,
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: _label,
              maxLength: 120,
              decoration: const InputDecoration(labelText: '名称（可选）'),
            ),
            TextField(
              controller: _note,
              maxLength: 8000,
              minLines: 3,
              maxLines: 8,
              decoration: InputDecoration(
                labelText: widget.kind == 'note' ? '笔记内容' : '附注（可选）',
                errorText: _error,
              ),
            ),
          ],
        ),
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('取消'),
      ),
      FilledButton(
        onPressed: () {
          if (widget.kind == 'note' && _note.text.trim().isEmpty) {
            setState(() => _error = '请填写笔记内容');
            return;
          }
          Navigator.pop(
            context,
            ReadingMarkDraft(_label.text.trim(), _note.text.trim()),
          );
        },
        child: const Text('保存'),
      ),
    ],
  );
}

class ReadingMarksPage extends StatefulWidget {
  const ReadingMarksPage({
    super.key,
    required this.store,
    required this.bookId,
    required this.canDisplay,
    required this.onSource,
    this.onExplain,
    this.readOnly = false,
    this.sourceActionLabel = '回到原文',
    this.scopeChanges,
  });
  final ReaderStore store;
  final int bookId;
  final Future<bool> Function(SourceSelection) canDisplay;
  final void Function(SourceSelection) onSource;
  final ValueChanged<SourceSelection>? onExplain;
  final bool readOnly;
  final String sourceActionLabel;
  final Listenable? scopeChanges;
  @override
  State<ReadingMarksPage> createState() => _ReadingMarksPageState();
}

class _ReadingMarksPageState extends State<ReadingMarksPage> {
  List<ReadingMark> _items = [];
  final _previous = <int?>[];
  int? _before;
  String? _kind, _error;
  bool _loading = true;
  int _epoch = 0;
  int _scopeEpoch = 0;
  @override
  void initState() {
    super.initState();
    widget.scopeChanges?.addListener(_scopeChanged);
    _load();
  }

  void _scopeChanged() {
    if (!mounted) return;
    _scopeEpoch++;
    _load();
  }

  @override
  void didUpdateWidget(ReadingMarksPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.scopeChanges != widget.scopeChanges) {
      oldWidget.scopeChanges?.removeListener(_scopeChanged);
      widget.scopeChanges?.addListener(_scopeChanged);
      _scopeChanged();
    }
  }

  Future<void> _load() async {
    final epoch = ++_epoch;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final items = await widget.store.readingMarks(
        widget.bookId,
        kind: _kind,
        before: _before,
      );
      if (mounted && epoch == _epoch) setState(() => _items = items);
    } catch (_) {
      if (mounted && epoch == _epoch) setState(() => _error = '标记读取失败，请重试');
    } finally {
      if (mounted && epoch == _epoch) setState(() => _loading = false);
    }
  }

  Future<void> _edit(ReadingMark mark) async {
    final draft = await editReadingMarkDialog(
      context,
      kind: mark.kind,
      label: mark.label,
      note: mark.note,
    );
    if (draft == null || !mounted) return;
    try {
      await widget.store.editReadingMark(
        widget.bookId,
        mark.id,
        label: draft.label,
        note: draft.note,
      );
      if (mounted) await _load();
    } catch (_) {
      if (mounted) setState(() => _error = '标记保存失败，原记录仍保留');
    }
  }

  Future<void> _delete(ReadingMark mark) async {
    final yes = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('删除这条${readingMarkName(mark.kind)}？'),
        content: const Text('删除此标记及附注；书籍原文仍保留。'),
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
    if (yes != true || !mounted) return;
    try {
      await widget.store.deleteReadingMark(widget.bookId, mark.id);
      if (mounted) await _load();
    } catch (_) {
      if (mounted) setState(() => _error = '删除失败，请重试');
    }
  }

  @override
  Widget build(BuildContext context) => PaperPage(
    appBar: AppBar(title: Text(widget.readOnly ? '选择原文上下文' : '书签、划线与笔记')),
    body: SafeArea(
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.all(12),
            child: DropdownButtonFormField<String>(
              initialValue: _kind ?? 'all',
              decoration: const InputDecoration(labelText: '标记类型'),
              items: const [
                DropdownMenuItem(value: 'all', child: Text('全部')),
                DropdownMenuItem(value: 'bookmark', child: Text('书签')),
                DropdownMenuItem(value: 'highlight', child: Text('划线')),
                DropdownMenuItem(value: 'note', child: Text('笔记')),
              ],
              onChanged: _loading
                  ? null
                  : (value) {
                      _kind = value == 'all' ? null : value;
                      _before = null;
                      _previous.clear();
                      _load();
                    },
            ),
          ),
          if (_error != null)
            Padding(
              padding: const EdgeInsets.all(12),
              child: Row(
                children: [
                  Expanded(child: Text(_error!)),
                  TextButton(onPressed: _load, child: const Text('重试')),
                ],
              ),
            ),
          Expanded(
            child: _loading
                ? const Center(child: CircularProgressIndicator())
                : _items.isEmpty
                ? const Center(child: Text('这一页还没有标记'))
                : ListView.builder(
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    itemCount: _items.length,
                    itemBuilder: (_, index) {
                      final mark = _items[index];
                      return _MarkCard(
                        key: ValueKey((mark.id, mark.updated, _scopeEpoch)),
                        store: widget.store,
                        mark: mark,
                        canDisplay: widget.canDisplay,
                        onEdit: () => _edit(mark),
                        onDelete: () => _delete(mark),
                        onSource: () => widget.onSource(mark.source),
                        onExplain: widget.onExplain,
                        readOnly: widget.readOnly,
                        sourceActionLabel: widget.sourceActionLabel,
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
                  onPressed: _loading || _previous.isEmpty
                      ? null
                      : () {
                          _before = _previous.removeLast();
                          _load();
                        },
                  child: const Text('较新记录'),
                ),
                Text('每页最多 20 条 · 第 ${_previous.length + 1} 页'),
                TextButton(
                  onPressed: _loading || _items.length < 20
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
  @override
  void dispose() {
    _epoch++;
    widget.scopeChanges?.removeListener(_scopeChanged);
    super.dispose();
  }
}

class _MarkCard extends StatefulWidget {
  const _MarkCard({
    super.key,
    required this.store,
    required this.mark,
    required this.canDisplay,
    required this.onEdit,
    required this.onDelete,
    required this.onSource,
    this.onExplain,
    this.readOnly = false,
    this.sourceActionLabel = '回到原文',
  });
  final ReaderStore store;
  final ReadingMark mark;
  final Future<bool> Function(SourceSelection) canDisplay;
  final VoidCallback onEdit, onDelete, onSource;
  final ValueChanged<SourceSelection>? onExplain;
  final bool readOnly;
  final String sourceActionLabel;
  @override
  State<_MarkCard> createState() => _MarkCardState();
}

class _MarkCardState extends State<_MarkCard> {
  late final Future<bool> _allowed = _check();
  late Future<SourceSelection?> _explainable = _checkExplainable();
  bool _explaining = false;
  bool _revealed = false;
  Future<bool> _check() async {
    try {
      return await widget.canDisplay(widget.mark.source);
    } catch (_) {
      return false;
    }
  }

  Future<SourceSelection?> _checkExplainable() async {
    if (widget.onExplain == null) return null;
    try {
      await widget.store.requireAiOriginalAllowed(widget.mark.source.bookId);
      final current = await widget.store.projectSource(widget.mark.source);
      if (current.displayText.trim().isEmpty ||
          !await widget.canDisplay(current)) {
        return null;
      }
      return current;
    } catch (_) {
      return null;
    }
  }

  Future<void> _explain() async {
    if (_explaining || widget.onExplain == null) return;
    final checking = _checkExplainable();
    setState(() {
      _explaining = true;
      _explainable = checking;
    });
    try {
      final current = await checking;
      if (!mounted) return;
      if (current == null) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('这条标记的原文已变化、被过滤或超出允许范围，未发送请求。')),
        );
        return;
      }
      // Viewing a historical mark never navigates or grants reading permission.
      // The application callback performs its final request-time scope checks.
      widget.onExplain?.call(current);
    } finally {
      if (mounted) setState(() => _explaining = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final mark = widget.mark, source = mark.source;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    '${readingMarkName(mark.kind)} · [${source.start}, ${source.end})',
                  ),
                ),
                if (!widget.readOnly)
                  IconButton(
                    tooltip: '删除标记',
                    onPressed: widget.onDelete,
                    icon: const Icon(Icons.delete_outline),
                  ),
              ],
            ),
            Text(
              mark.created.isEmpty
                  ? '旧版划线 · 创建时间未知'
                  : (DateTime.tryParse(mark.created) ??
                            DateTime.fromMillisecondsSinceEpoch(0))
                        .toLocal()
                        .toString()
                        .split('.')
                        .first,
            ),
            FutureBuilder<bool>(
              future: _allowed,
              builder: (context, snapshot) {
                if (snapshot.connectionState != ConnectionState.done) {
                  return const Text('正在核对允许范围…');
                }
                if (snapshot.data != true && !_revealed) {
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text('这条标记超出当前允许范围，内容已折叠。'),
                      TextButton(
                        onPressed: () => setState(() => _revealed = true),
                        child: const Text('主动查看这条阅读标记'),
                      ),
                    ],
                  );
                }
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (mark.label.isNotEmpty) SelectableText(mark.label),
                    Container(
                      margin: const EdgeInsets.symmetric(vertical: 10),
                      padding: const EdgeInsets.fromLTRB(14, 4, 8, 4),
                      decoration: BoxDecoration(
                        border: Border(
                          left: BorderSide(
                            color: Theme.of(context).colorScheme.primary,
                            width: 2,
                          ),
                        ),
                      ),
                      child: SelectableText(
                        source.displayText.trim().isEmpty
                            ? '原文已被本书过滤规则隐藏'
                            : source.displayText,
                        style: Theme.of(context).textTheme.bodyLarge
                            ?.copyWith(height: 1.65),
                      ),
                    ),
                    if (mark.note.isNotEmpty)
                      Padding(
                        padding: const EdgeInsets.only(top: 8),
                        child: SelectableText(mark.note),
                      ),
                    Wrap(
                      spacing: 8,
                      children: [
                        TextButton(
                          onPressed: source.displayText.trim().isEmpty
                              ? null
                              : widget.onSource,
                          child: Text(widget.sourceActionLabel),
                        ),
                        if (widget.onExplain != null)
                          FutureBuilder<SourceSelection?>(
                            future: _explainable,
                            builder: (context, eligibility) => TextButton.icon(
                              key: ValueKey(('explain-reading-mark', mark.id)),
                              onPressed:
                                  !_explaining &&
                                      snapshot.data == true &&
                                      eligibility.connectionState ==
                                          ConnectionState.done &&
                                      eligibility.data != null
                                  ? _explain
                                  : null,
                              icon: const Icon(Icons.auto_awesome_outlined),
                              label: const Text('解释这段'),
                            ),
                          ),
                        if (!widget.readOnly)
                          TextButton(
                            onPressed: widget.onEdit,
                            child: const Text('编辑'),
                          ),
                        TextButton(
                          onPressed: () => copyTextForUser(
                            context,
                            [
                              mark.label,
                              source.displayText,
                              mark.note,
                            ].where((s) => s.isNotEmpty).join('\n\n'),
                          ),
                          child: const Text('复制'),
                        ),
                      ],
                    ),
                  ],
                );
              },
            ),
          ],
        ),
      ),
    );
  }
}
