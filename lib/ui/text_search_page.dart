import 'package:flutter/material.dart';

import 'paper_page.dart';

import '../data/text_search.dart';
import '../core/text_blocks.dart';

class TextSearchView extends StatefulWidget {
  const TextSearchView({
    super.key,
    required this.search,
    required this.onJump,
    required this.strict,
  });
  final Future<TextSearchPage> Function(
    String,
    int,
    bool,
    bool Function(),
    void Function(int, int),
  )
  search;
  final ValueChanged<SourceSelection> onJump;
  final bool strict;
  @override
  State<TextSearchView> createState() => _TextSearchViewState();
}

class _TextSearchViewState extends State<TextSearchView>
    with WidgetsBindingObserver {
  final _query = TextEditingController();
  List<TextSearchHit> _hits = [];
  int? _next;
  bool _busy = false,
      _cancelled = false,
      _caseSensitive = false,
      _searched = false;
  int _epoch = 0;
  String _last = '', _error = '';
  double? _progress;
  final _scroll = ScrollController();
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) _cancelled = true;
  }

  @override
  void dispose() {
    _epoch++;
    _cancelled = true;
    WidgetsBinding.instance.removeObserver(this);
    _query.dispose();
    _scroll.dispose();
    super.dispose();
  }

  Future<void> _run({bool next = false}) async {
    if (_busy) return;
    final query = next ? _last : _query.text;
    if (query.isEmpty || query.length > 128) {
      setState(() => _error = '请输入 1–128 字符');
      return;
    }
    final token = ++_epoch;
    FocusScope.of(context).unfocus();
    setState(() {
      _busy = true;
      _cancelled = false;
      _error = '';
      _progress = null;
    });
    try {
      final page = await widget.search(
        query,
        next ? _next ?? 0 : 0,
        _caseSensitive,
        () => !mounted || token != _epoch || _cancelled,
        (done, total) {
          if (mounted && token == _epoch) {
            setState(() => _progress = total == 0 ? 1 : done / total);
          }
        },
      );
      if (!mounted || token != _epoch || _cancelled) return;
      setState(() {
        _hits = page.hits;
        _next = page.nextOffset;
        _last = query;
        _searched = true;
      });
      if (_scroll.hasClients) _scroll.jumpTo(0);
    } catch (e) {
      if (mounted) {
        setState(
          () => _error = _cancelled
              ? '查找已暂停，点击查找可重新开始。'
              : e is StateError
              ? e.message.toString()
              : '查找失败，请重试。',
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => PaperPage(
    appBar: AppBar(title: const Text('本书文本查找')),
    body: ListView(
      controller: _scroll,
      children: [
        Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                widget.strict ? '严格防剧透：只显示当前允许范围内的结果和上下文。' : '本地查找整本书，不请求 AI。',
              ),
              Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: _query,
                      key: const ValueKey('book-search-query'),
                      maxLength: 128,
                      decoration: const InputDecoration(
                        labelText: '按原文查找（普通文本）',
                      ),
                      onSubmitted: (_) => _run(),
                    ),
                  ),
                  const SizedBox(width: 8),
                  FilledButton(
                    onPressed: _busy ? null : () => _run(),
                    child: const Text('查找'),
                  ),
                ],
              ),
              Row(
                children: [
                  Checkbox(
                    value: _caseSensitive,
                    onChanged: _busy
                        ? null
                        : (v) => setState(() {
                            _caseSensitive = v!;
                            _next = null;
                          }),
                  ),
                  const Expanded(child: Text('区分英文大小写')),
                  if (_busy)
                    TextButton(
                      onPressed: () => setState(() => _cancelled = true),
                      child: const Text('暂停查找'),
                    ),
                ],
              ),
              if (_busy) LinearProgressIndicator(value: _progress),
              if (_error.isNotEmpty)
                Text(
                  _error,
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (_searched) Text('匹配“$_last” · 本批 ${_hits.length} 条'),
              if (_searched && !_busy && _hits.isEmpty)
                const Text('当前允许范围内没有找到匹配。'),
              for (final hit in _hits)
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text(hit.excerpt.displayText),
                  subtitle: Text('原文位置 [${hit.start}, ${hit.end})'),
                  trailing: const Icon(Icons.subdirectory_arrow_left),
                  onTap: _busy
                      ? null
                      : () => widget.onJump(
                          SourceSelection(
                            hit.excerpt.bookId,
                            hit.start,
                            hit.end,
                            hit.excerpt.text.substring(
                              hit.start - hit.excerpt.start,
                              hit.end - hit.excerpt.start,
                            ),
                          ),
                        ),
                ),
              if (_next != null)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 16),
                  child: OutlinedButton(
                    onPressed: _busy ? null : () => _run(next: true),
                    child: const Text('下一批匹配'),
                  ),
                ),
            ],
          ),
        ),
      ],
    ),
  );
}
