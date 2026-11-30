import 'dart:async';

import 'package:flutter/material.dart';

import 'paper_page.dart';

import '../ai/task_routes.dart';
import '../ai/repository.dart';
import '../data/reader_store.dart';
import 'ai_quota_page.dart';

class AiUsagePage extends StatefulWidget {
  const AiUsagePage({super.key, required this.store, this.bookId});
  final ReaderStore store;
  final int? bookId;
  @override
  State<AiUsagePage> createState() => _AiUsagePageState();
}

class _AiUsagePageState extends State<AiUsagePage> {
  AiUsageTotals? _totals;
  AiUsageCosts? _costs;
  List<AiUsageAttempt> _items = [];
  final _cursors = <int?>[null];
  final _scroll = ScrollController();
  int _page = 0, _epoch = 0;
  late bool _all = widget.bookId == null;
  bool _loading = true;
  String? _error;
  AiUsageFilter _filter = const AiUsageFilter();
  String _filterLabel = '全部接口 · 全部任务 · 全部日期';
  int _days = 0;
  DateTimeRange? _custom;
  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  @override
  void dispose() {
    _epoch++;
    _scroll.dispose();
    super.dispose();
  }

  Future<void> _load({bool resetScroll = false}) async {
    if (_days > 0) {
      final now = DateTime.now();
      final from = DateTime(now.year, now.month, now.day - _days + 1);
      if (_filter.from == null || !_filter.from!.isAtSameMomentAs(from)) {
        _filter = AiUsageFilter(
          profileId: _filter.profileId,
          task: _filter.task,
          from: from,
          until: DateTime(now.year, now.month, now.day + 1),
        );
        _page = 0;
        _cursors
          ..clear()
          ..add(null);
        _items = [];
        _totals = null;
        resetScroll = true;
      }
    }
    final epoch = ++_epoch, book = _all ? null : widget.bookId;
    final before = _cursors[_page];
    final filter = _filter;
    setState(() => _loading = true);
    try {
      final snapshot = await widget.store.transaction(() async {
        final totals = await widget.store.usageTotals(
          bookId: book,
          filter: filter,
        );
        final rows = await widget.store.usageAttempts(
          bookId: book,
          before: before,
          filter: filter,
        );
        final costs = await widget.store.usageCosts(
          bookId: book,
          filter: filter,
        );
        return (totals, rows, costs);
      });
      if (!mounted || epoch != _epoch) {
        return;
      }
      setState(() {
        _totals = snapshot.$1;
        _costs = snapshot.$3;
        _items = snapshot.$2;
        _error = null;
      });
      if (resetScroll && _scroll.hasClients) {
        _scroll.jumpTo(0);
      }
    } catch (_) {
      if (mounted && epoch == _epoch) {
        setState(() => _error = '用量读取失败，请重试');
      }
    } finally {
      if (mounted && epoch == _epoch) {
        setState(() => _loading = false);
      }
    }
  }

  void _scope(bool all) {
    _all = all;
    _totals = null;
    _items = [];
    _page = 0;
    _cursors
      ..clear()
      ..add(null);
    unawaited(_load(resetScroll: true));
  }

  void _next() {
    if (_items.isEmpty) {
      return;
    }
    if (_cursors.length == _page + 1) {
      _cursors.add(_items.last.id);
    } else {
      _cursors[_page + 1] = _items.last.id;
    }
    _page++;
    unawaited(_load(resetScroll: true));
  }

  Future<void> _filters() async {
    List<({String id, String name})> profiles;
    try {
      profiles = await widget.store.usageProfiles();
    } catch (_) {
      if (mounted) setState(() => _error = '接口筛选读取失败，请重试');
      return;
    }
    if (!mounted) return;
    var profile = _filter.profileId ?? '',
        task = _filter.task ?? '',
        days = _days;
    var custom = _custom;
    String? error;
    final accepted = await showDialog<bool>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, update) => AlertDialog(
          title: const Text('筛选 AI 用量'),
          content: SizedBox(
            width: 420,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  DropdownButtonFormField<String>(
                    initialValue: profile,
                    isExpanded: true,
                    decoration: const InputDecoration(labelText: '接口'),
                    key: const ValueKey('usage-profile-filter'),
                    items: [
                      const DropdownMenuItem(value: '', child: Text('全部接口')),
                      if (profile.isNotEmpty &&
                          !profiles.any((p) => p.id == profile))
                        DropdownMenuItem(
                          value: profile,
                          child: Text('先前接口 $profile'),
                        ),
                      for (final p in profiles)
                        DropdownMenuItem(
                          value: p.id,
                          child: Text(
                            '${p.name} · ${p.id}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                    ],
                    onChanged: (v) => update(() => profile = v ?? ''),
                  ),
                  const SizedBox(height: 12),
                  DropdownButtonFormField<String>(
                    initialValue: task,
                    isExpanded: true,
                    decoration: const InputDecoration(labelText: '任务'),
                    key: const ValueKey('usage-task-filter'),
                    items: [
                      const DropdownMenuItem(value: '', child: Text('全部任务')),
                      for (final t in AiTask.values)
                        DropdownMenuItem(value: t.name, child: Text(t.label)),
                    ],
                    onChanged: (v) => update(() => task = v ?? ''),
                  ),
                  const SizedBox(height: 12),
                  DropdownButtonFormField<int>(
                    initialValue: days,
                    isExpanded: true,
                    key: ValueKey('usage-date-filter-$days'),
                    decoration: const InputDecoration(labelText: '本地日期'),
                    items: const [
                      DropdownMenuItem(value: 0, child: Text('全部日期')),
                      DropdownMenuItem(value: 1, child: Text('今天')),
                      DropdownMenuItem(value: 7, child: Text('最近 7 天')),
                      DropdownMenuItem(value: 30, child: Text('最近 30 天')),
                      DropdownMenuItem(value: -1, child: Text('自定义日期')),
                    ],
                    onChanged: (v) => update(() => days = v ?? 0),
                  ),
                  TextButton(
                    onPressed: () async {
                      final range = await showDateRangePicker(
                        context: context,
                        firstDate: DateTime(2000),
                        lastDate: DateTime(2100, 12, 31),
                        initialDateRange: custom,
                      );
                      if (!context.mounted || range == null) return;
                      update(() {
                        custom = range;
                        days = -1;
                        error = null;
                      });
                    },
                    child: Text(
                      custom == null
                          ? '选择日期范围'
                          : '${custom!.start.toString().split(' ').first} — ${custom!.end.toString().split(' ').first}',
                    ),
                  ),
                  const Text('包含所选首尾日期。接口列表展示最近 200 个有记录的接口，已删除的接口记录仍保留。'),
                  if (error != null) Text(error!),
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('取消'),
            ),
            FilledButton(
              key: const ValueKey('usage-filter-apply'),
              onPressed: () {
                if (days == -1 && custom == null) {
                  update(() => error = '请先选择日期范围');
                  return;
                }
                Navigator.pop(context, true);
              },
              child: const Text('应用筛选'),
            ),
          ],
        ),
      ),
    );
    if (!mounted || accepted != true) return;
    DateTime? from, until;
    final now = DateTime.now();
    if (days > 0) {
      from = DateTime(now.year, now.month, now.day - days + 1);
      until = DateTime(now.year, now.month, now.day + 1);
    }
    if (days == -1) {
      from = custom!.start;
      final end = custom!.end;
      until = DateTime(end.year, end.month, end.day + 1);
    }
    _filter = AiUsageFilter(
      profileId: profile.isEmpty ? null : profile,
      task: task.isEmpty ? null : task,
      from: from,
      until: until,
    );
    _days = days;
    _custom = custom;
    final name =
        profiles.where((p) => p.id == profile).firstOrNull?.name ?? profile;
    final taskName =
        AiTask.values.where((t) => t.name == task).firstOrNull?.label ?? '全部任务';
    _filterLabel =
        '${profile.isEmpty ? '全部接口' : name} · $taskName · ${days == 0
            ? '全部日期'
            : days == -1
            ? '自定义日期'
            : days == 1
            ? '今天'
            : '最近 $days 天'}';
    _scope(_all);
  }

  Future<void> _quota() async {
    await Navigator.push<void>(
      context,
      MaterialPageRoute(
        builder: (_) => AiQuotaPage(
          repository: AiRepository(widget.store),
          bookId: widget.bookId!,
        ),
      ),
    );
    if (mounted) await _load();
  }

  @override
  Widget build(BuildContext context) => PaperPage(
    appBar: AppBar(
      title: const Text('AI 用量'),
      actions: [
        IconButton(
          tooltip: '刷新用量',
          onPressed: _loading ? null : _load,
          icon: const Icon(Icons.refresh),
        ),
      ],
    ),
    body: ListView.builder(
      controller: _scroll,
      key: const ValueKey('usage-list'),
      padding: const EdgeInsets.all(16),
      itemCount: _items.length + 2,
      itemBuilder: (context, index) {
        if (index == 0) {
          return _header(context);
        }
        if (index == _items.length + 1) {
          return Wrap(
            spacing: 12,
            alignment: WrapAlignment.center,
            children: [
              TextButton(
                onPressed: _loading || _page == 0
                    ? null
                    : () {
                        _page--;
                        unawaited(_load(resetScroll: true));
                      },
                child: const Text('较新的记录'),
              ),
              Text('第 ${_page + 1} 页'),
              TextButton(
                onPressed: _loading || _items.length < 30 ? null : _next,
                child: const Text('较早的记录'),
              ),
            ],
          );
        }
        return _record(context, _items[index - 1]);
      },
    ),
  );

  Widget _header(BuildContext context) {
    final totals = _totals;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (widget.bookId != null)
          SegmentedButton<bool>(
            segments: const [
              ButtonSegment(value: false, label: Text('本书')),
              ButtonSegment(value: true, label: Text('全书库')),
            ],
            selected: {_all},
            onSelectionChanged: _loading
                ? null
                : (value) => _scope(value.single),
          ),
        if (_loading) const LinearProgressIndicator(),
        if (_error != null) Text(_error!),
        Wrap(
          spacing: 8,
          children: [
            TextButton.icon(
              key: const ValueKey('usage-filters'),
              onPressed: _loading ? null : _filters,
              icon: const Icon(Icons.filter_list),
              label: const Text('筛选用量'),
            ),
            if (widget.bookId != null)
              TextButton.icon(
                key: const ValueKey('usage-quota'),
                onPressed: _loading ? null : _quota,
                icon: const Icon(Icons.speed),
                label: const Text('本书额度'),
              ),
          ],
        ),
        Text(_filterLabel),
        if (totals != null)
          Card(
            key: const ValueKey('usage-summary'),
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '接口报告 ${totals.reportedTokens} token',
                    style: Theme.of(context).textTheme.titleLarge,
                  ),
                  const SizedBox(height: 8),
                  Text(
                    '${totals.calls} 次任务 · ${totals.attempts} 次尝试 · ${totals.reportedAttempts} 次提供用量',
                  ),
                  Text(
                    '${totals.unknownAttempts} 次未返回有效总量 · ${totals.pendingAttempts} 次进行中',
                  ),
                  Text(
                    '已报告输入 ${totals.reportedInputTokens} token（${totals.inputReportedAttempts} 次）'
                    ' · 输出 ${totals.reportedOutputTokens} token（${totals.outputReportedAttempts} 次）',
                  ),
                  if (_costs != null) ...[
                    for (final cost in _costs!.currencies.take(20))
                      Text(
                        '按保存单价估算 ${cost.amount.display} · ${cost.attempts} 次尝试',
                      ),
                    if (_costs!.currencies.length > 20)
                      Text(
                        '另有 ${_costs!.currencies.length - 20} 种币种，请按接口筛选查看。',
                      ),
                    Text(
                      '${totals.attempts - _costs!.pricedAttempts} 次单价或用量统计不完整／不一致，未计入金额',
                    ),
                  ],
                  if (totals.unknownAttempts > 0)
                    Text(
                      '未知记录的本地文本估算：${totals.estimatedTextMin}–${totals.estimatedTextMax} token',
                    ),
                ],
              ),
            ),
          ),
        const Text('从 0.23 开始记录。旧解释原有用量仍保留在解释历史中。'),
        const SizedBox(height: 8),
        const Text(
          '本地估算根据已提交与接收文本计算。金额按每次请求保存的手填单价分别计算，币种不相加；缓存输入也使用统一输入单价，不代表缓存折扣。中断可能遗漏未接收输出，实际计费请以接口账单为准。',
        ),
        const SizedBox(height: 12),
        if (!_loading && _items.isEmpty) const Text('这里还没有用量记录。'),
      ],
    );
  }

  Widget _record(BuildContext context, AiUsageAttempt row) {
    final task =
        AiTask.values.where((t) => t.name == row.task).firstOrNull?.label ??
        '其他任务';
    final state =
        const {
          'running': '进行中',
          'complete': '完成',
          'failed': '失败',
          'cancelled': '已取消',
          'retried': '已重试',
          'interrupted': '上次中断',
        }[row.state] ??
        row.state;
    final time =
        DateTime.tryParse(row.started)?.toLocal().toString().split('.').first ??
        '时间未知';
    return Card(
      key: ValueKey('usage-row-${row.id}'),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '$task · $state',
              style: Theme.of(context).textTheme.titleMedium,
            ),
            if (_all) Text(row.bookTitle),
            Text('${row.profileName} · ${row.model}'),
            Text('#${row.id} · 第 ${row.attempt} 次尝试 · $time'),
            Text(
              row.reportedTotal == null
                  ? row.reportedInput == null && row.reportedOutput == null
                        ? '接口未报告用量'
                        : '接口未报告总量（输入／输出单独记录）'
                  : '接口报告 ${row.reportedTotal} token',
            ),
            if (row.reportedTotal == null)
              Text(
                '文本估算 ${row.estimatedTextMin}–${row.estimatedTextMax} token',
              ),
            Text(
              '接口输入 ${row.reportedInput ?? "未知"} · 输出 ${row.reportedOutput ?? "未知"} token',
            ),
            if (row.reportedCachedInput != null)
              Text('其中缓存输入 ${row.reportedCachedInput} token（已包含在输入中）'),
            if (row.approximateCharge != null)
              Text('按本次保存单价估算 ${row.approximateCharge!.display}'),
            if (!row.reportedCountsConsistent)
              const Text('接口总量与输入／输出之和不一致，未计算金额'),
          ],
        ),
      ),
    );
  }
}
