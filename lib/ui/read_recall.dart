import 'package:flutter/material.dart';

import '../core/read_scope.dart';
import '../core/text_blocks.dart';
import '../data/reader_store.dart';

class ReadRecallPage extends StatefulWidget {
  const ReadRecallPage({
    super.key,
    required this.store,
    required this.bookId,
    required this.position,
    required this.search,
    required this.onJump,
    required this.onExplain,
    required this.onReadChanged,
  });
  final ReaderStore store;
  final int bookId, position;
  final Future<List<SourceSelection>> Function(String, bool Function()) search;
  final ValueChanged<SourceSelection> onJump;
  final void Function(SourceSelection, String) onExplain;
  final VoidCallback onReadChanged;
  @override
  State<ReadRecallPage> createState() => _ReadRecallPageState();
}

class _ReadRecallPageState extends State<ReadRecallPage>
    with WidgetsBindingObserver {
  final _query = TextEditingController();
  List<SourceSelection> _results = [];
  int _readUnits = 0, _rangeCount = 0;
  int _token = 0;
  bool _busy = false, _cancel = false, _searched = false, _searching = false;
  String? _error;
  String _lastQuery = '';
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _refreshStats();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) _cancel = true;
  }

  Future<void> _refreshStats() async {
    try {
      final stats = await widget.store.readStatistics(widget.bookId);
      if (mounted) {
        setState(() {
          _readUnits = stats.units;
          _rangeCount = stats.ranges;
        });
      }
    } catch (_) {
      if (mounted) setState(() => _error = '已读统计读取失败');
    }
  }

  Future<void> _search() async {
    if (_busy) return;
    final query = _query.text.trim();
    if (query.length < 2 || query.length > 100) {
      setState(() => _error = '请输入 2–100 字的人物名、词语或短问题');
      return;
    }
    final token = ++_token;
    FocusScope.of(context).unfocus();
    setState(() {
      _busy = true;
      _searching = true;
      _cancel = false;
      _error = null;
    });
    try {
      final rows = await widget.search(
        query,
        () => !mounted || token != _token || _cancel,
      );
      if (mounted && token == _token && !_cancel) {
        setState(() {
          _results = rows;
          _lastQuery = query;
          _searched = true;
        });
      }
    } catch (e) {
      if (mounted) {
        setState(
          () => _error = e is StateError ? e.message.toString() : '本地查找失败，请重试',
        );
      }
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _searching = false;
        });
      }
    }
  }

  Future<void> _changeRead(bool clear) async {
    if (_busy) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        scrollable: true,
        title: Text(clear ? '清空本书已读范围？' : '确认之前的内容都已读过？'),
        content: Text(
          clear
              ? '会清空已读范围和本地检索索引。阅读位置、划线、解释与草稿保留；旧回答继续追问时会重新校验范围。'
              : '将原文 [0, ${widget.position}) 标记为已读，包括此前跳过的内容。这会扩大严格模式可使用的资料范围，请确认自己已阅读。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(clear ? '清空已读' : '确认已读'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      if (clear) {
        await widget.store.clearRead(widget.bookId);
      } else {
        await widget.store.markRead(widget.bookId, [
          SourceRange(0, widget.position),
        ]);
      }
      widget.onReadChanged();
      if (mounted) {
        setState(() {
          _results = [];
          _searched = false;
        });
      }
      await _refreshStats();
    } catch (_) {
      if (mounted) setState(() => _error = '已读范围修改失败，请重试');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _token++;
    _cancel = true;
    _query.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('已读前文')),
    body: Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 800),
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            TextField(
              key: const ValueKey('recall-query'),
              controller: _query,
              maxLength: 100,
              textInputAction: TextInputAction.search,
              onSubmitted: (_) => _search(),
              decoration: const InputDecoration(
                labelText: '人物名 / 词语 / 短问题',
                hintText: '例如：林舟、银狐、这把钥匙',
                border: OutlineInputBorder(),
              ),
            ),
            Wrap(
              spacing: 8,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                FilledButton.icon(
                  onPressed: _busy ? null : _search,
                  icon: const Icon(Icons.search),
                  label: const Text('查找已读前文'),
                ),
                if (_searching)
                  TextButton(
                    onPressed: () => setState(() => _cancel = true),
                    child: const Text('停止查找'),
                  ),
              ],
            ),
            const SizedBox(height: 8),
            const Text(
              '本地查找不消耗 API token。结果受本书当前防剧透策略限制；首次查找会补建已读索引，可停止并在下次继续。最多显示 20 个相关片段。',
            ),
            if (_busy) const LinearProgressIndicator(),
            if (_error != null)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 8),
                child: Text(
                  _error!,
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
              ),
            const SizedBox(height: 12),
            if (_searched)
              Text(
                '“$_lastQuery” · ${_results.isEmpty ? '没有匹配的允许片段；不代表书中没有相关内容' : '找到 ${_results.length} 个相关片段'}',
              ),
            for (final source in _results)
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(12),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '原文 [${source.start}, ${source.end})',
                        style: Theme.of(context).textTheme.labelMedium,
                      ),
                      SelectableText(
                        source.displayText,
                        style: const TextStyle(height: 1.6),
                      ),
                      Wrap(
                        spacing: 8,
                        children: [
                          TextButton.icon(
                            onPressed: _busy
                                ? null
                                : () => widget.onJump(source),
                            icon: const Icon(Icons.menu_book),
                            label: const Text('回到原文'),
                          ),
                          TextButton.icon(
                            onPressed: _busy
                                ? null
                                : () => widget.onExplain(source, _lastQuery),
                            icon: const Icon(Icons.auto_awesome),
                            label: const Text('AI 回顾这段'),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
            const Divider(height: 32),
            ExpansionTile(
              key: const PageStorageKey('read-range-manager'),
              title: const Text('已读范围管理'),
              subtitle: Text('累计 $_readUnits 个原文单元 · $_rangeCount 段连续范围'),
              children: [
                const Text('阅读位置、最远到达和实际已读分别保存。快速滚动和跳章不会补齐已读空隙。'),
                Wrap(
                  spacing: 8,
                  children: [
                    TextButton(
                      onPressed: _busy || widget.position <= 0
                          ? null
                          : () => _changeRead(false),
                      child: const Text('标记当前位置之前已读'),
                    ),
                    TextButton(
                      onPressed: _busy || _readUnits == 0
                          ? null
                          : () => _changeRead(true),
                      child: const Text('清空本书已读范围'),
                    ),
                  ],
                ),
              ],
            ),
          ],
        ),
      ),
    ),
  );
}
