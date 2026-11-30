import 'package:flutter/material.dart';

import 'paper_page.dart';

import '../reports/controller.dart';
import '../reports/coverage.dart';

class ReportCoverageScreen extends StatefulWidget {
  const ReportCoverageScreen({
    super.key,
    required this.controller,
    required this.bookId,
    this.scopeChanges,
  });
  final ReportController controller;
  final int bookId;
  final Listenable? scopeChanges;
  @override
  State<ReportCoverageScreen> createState() => _ReportCoverageScreenState();
}

class _ReportCoverageScreenState extends State<ReportCoverageScreen>
    with WidgetsBindingObserver {
  ReportCoveragePage? _value;
  String? _error;
  var _generation = 0, _scanned = 0, _page = 0;
  bool _busy = false;
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    widget.scopeChanges?.addListener(_scopeChanged);
    _load(0);
  }

  @override
  void dispose() {
    _generation++;
    widget.scopeChanges?.removeListener(_scopeChanged);
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed && _busy) _stop();
  }

  void _scopeChanged() {
    _generation++;
    _value = null;
    _load(0);
  }

  void _stop() {
    _generation++;
    setState(() {
      _busy = false;
      _error = '已停止本地检查，原文与已有资料保持原样。';
    });
  }

  Future<void> _load(int page) async {
    final generation = ++_generation;
    setState(() {
      _busy = true;
      _scanned = 0;
      _error = null;
      _value = null;
      _page = page;
    });
    try {
      final value = await widget.controller.coverage(
        widget.bookId,
        page: page,
        cancelled: () => !mounted || generation != _generation,
        onProgress: (count) {
          if (mounted && generation == _generation && count % 20 == 0) {
            setState(() => _scanned = count);
          }
        },
      );
      if (mounted && generation == _generation) setState(() => _value = value);
    } on ReportCoverageCancelled {
      /* A stopped or superseded read publishes no stale result. */
    } catch (error) {
      if (mounted && generation == _generation) {
        setState(() => _error = '$error');
      }
    } finally {
      if (mounted && generation == _generation) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => PaperPage(
    appBar: AppBar(
      title: const Text('解析资料缺口'),
      actions: [
        IconButton(
          tooltip: '刷新资料缺口',
          onPressed: _busy ? null : () => _load(_page),
          icon: const Icon(Icons.refresh),
        ),
      ],
    ),
    body: ListView(
      key: const ValueKey('report-coverage-content'),
      padding: const EdgeInsets.all(20),
      children: [
        const Text(
          '只核对当前允许阅读范围内的有效已完成解析；准备任务、未完成或陈旧成果不算覆盖。过滤文字、空白和图片标记无需补解析。此页不读取 API 密钥、不请求 AI，也不会自动开始补解析。',
        ),
        if (_busy) ...[
          const LinearProgressIndicator(),
          Text('正在本地核对，已扫描 $_scanned 个章节…'),
          TextButton(
            key: const ValueKey('report-coverage-stop'),
            onPressed: _stop,
            child: const Text('停止检查'),
          ),
        ],
        if (_error != null)
          Text(_error!, key: const ValueKey('report-coverage-error')),
        if (_value case final value?) ...[
          Text(
            '当前允许的可解析原文 ${value.eligibleUnits} 单元 · 有效资料覆盖 ${value.coveredUnits} · 还缺 ${value.missingUnits}',
            key: const ValueKey('report-coverage-summary'),
          ),
          Text(
            '${value.missingChapters} / ${value.chapters} 个章节仍有资料缺口。${value.outsideScopeChapters} 个章节没有当前允许区间，其标题和正文不在清单中展开。',
          ),
          if (value.missingChapters == 0) const Text('当前允许范围内没有待补解析的缺口。'),
          for (final item in value.items)
            ListTile(
              key: ValueKey(
                'report-coverage-chapter-${item.ordinal ?? 'body'}',
              ),
              contentPadding: EdgeInsets.zero,
              title: Text(
                '${item.ordinal == null ? '' : '第 ${item.ordinal! + 1} 章 · '}${item.title}',
              ),
              subtitle: Text(
                '还缺 ${item.missingUnits} 单元 · ${item.rangeCount} 处原文范围\n${[for (final r in item.ranges) '[${r.start}, ${r.end})'].join('、')}${item.rangeCount > item.ranges.length ? '，其余范围未在本页逐条展开' : ''}',
              ),
            ),
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              TextButton(
                key: const ValueKey('report-coverage-prev'),
                onPressed: _page == 0 ? null : () => _load(_page - 1),
                child: const Text('上一页缺口'),
              ),
              Text('第 ${_page + 1} 页'),
              TextButton(
                key: const ValueKey('report-coverage-next'),
                onPressed: value.hasNext ? () => _load(_page + 1) : null,
                child: const Text('下一页缺口'),
              ),
            ],
          ),
        ],
      ],
    ),
  );
}
