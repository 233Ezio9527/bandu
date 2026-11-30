import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart' show Variable;
import 'package:flutter/material.dart';

import 'paper_page.dart';

import 'package:path/path.dart' as p;

import '../core/text_blocks.dart';
import '../data/library_files.dart';
import '../data/reader_store.dart';
import '../reports/controller.dart';
import '../reports/directions.dart';
import '../reports/export.dart';
import '../reports/structured_report.dart';
import '../reports/estimate.dart';
import 'ai_markdown.dart';
import 'report_coverage_page.dart';

String reportStatus(String value) => switch (value) {
  'preparing' => '本地准备中',
  'paused' => '已暂停',
  'running' => '生成中',
  'complete' => '已完成',
  'stale' => '资料已过期',
  'failed' => '准备失败',
  _ => value,
};

class ReportsPage extends StatefulWidget {
  const ReportsPage({
    super.key,
    required this.controller,
    required this.bookId,
    this.scopeChanges,
    this.onSource,
  });
  final ReportController controller;
  final int bookId;
  final Listenable? scopeChanges;
  final ValueChanged<SourceSelection>? onSource;
  @override
  State<ReportsPage> createState() => _ReportsPageState();
}

class _ReportsPageState extends State<ReportsPage> {
  final _focus = TextEditingController(), _limit = TextEditingController();
  final _directions = <String>{reportDirections.first};
  List<StoredReport> _reports = [];
  Map<int, ({int nodes, int complete, int materials})> _progress = {};
  final _estimates = <int, ReportEstimate>{};
  String? _error;
  bool _loading = true, _working = false;
  int? _before;
  final _previous = <int?>[];
  Timer? _refresh;
  int _epoch = 0;
  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_changed);
    _load();
  }

  @override
  void dispose() {
    _epoch++;
    _refresh?.cancel();
    widget.controller.removeListener(_changed);
    _focus.dispose();
    _limit.dispose();
    super.dispose();
  }

  void _changed() {
    if (!mounted) return;
    setState(() {});
    _refresh ??= Timer(const Duration(milliseconds: 500), () {
      _refresh = null;
      _load();
    });
  }

  Future<void> _load() async {
    final epoch = ++_epoch;
    try {
      final reports = await widget.controller.store.reports(
            widget.bookId,
            before: _before,
          ),
          progress = <int, ({int nodes, int complete, int materials})>{};
      for (final report in reports) {
        progress[report.id] = await widget.controller.store.reportProgress(
          report.id,
        );
      }
      if (mounted && epoch == _epoch) {
        setState(() {
          _reports = reports;
          _progress = progress;
          _loading = false;
        });
      }
    } catch (error) {
      if (mounted && epoch == _epoch) {
        setState(() {
          _error = '$error';
          _loading = false;
        });
      }
    }
  }

  Future<void> _prepare() async {
    final limit = _limit.text.trim().isEmpty
        ? 0
        : int.tryParse(_limit.text.trim());
    if (limit == null || limit < 0 || limit > 1000000000000) {
      setState(() => _error = '本次 token 上限请输入非负整数，留空不限');
      return;
    }
    setState(() {
      _working = true;
      _error = null;
    });
    try {
      final id = await widget.controller.prepare(
        widget.bookId,
        focus: composeReportDirections(_directions, _focus.text),
        tokenLimit: limit,
      );
      try {
        final estimate = await widget.controller.estimate(
          id,
          cancelled: () => !mounted,
        );
        if (mounted) _estimates[id] = estimate;
      } catch (error) {
        if (mounted) setState(() => _error = '报告已准备；本地用量估算暂不可用：$error');
      }
      _before = null;
      _previous.clear();
    } catch (error) {
      if (mounted) setState(() => _error = '$error');
    } finally {
      if (mounted) {
        setState(() => _working = false);
        await _load();
      }
    }
  }

  Future<void> _estimate(StoredReport report) async {
    setState(() {
      _working = true;
      _error = null;
    });
    try {
      final value = await widget.controller.estimate(
        report.id,
        cancelled: () => !mounted,
      );
      if (mounted) setState(() => _estimates[report.id] = value);
    } catch (error) {
      if (mounted) setState(() => _error = '$error');
    } finally {
      if (mounted) setState(() => _working = false);
    }
  }

  Future<void> _start(StoredReport report) async {
    setState(() {
      _working = true;
      _error = null;
    });
    try {
      final value = await widget.controller.estimate(
        report.id,
        cancelled: () => !mounted,
      );
      if (!mounted) return;
      setState(() => _estimates[report.id] = value);
    } catch (error) {
      if (mounted) setState(() => _error = '$error');
      return;
    } finally {
      if (mounted) setState(() => _working = false);
    }
    if (!mounted) return;
    unawaited(
      widget.controller
          .start(report.id)
          .catchError((Object error) {
            if (mounted) setState(() => _error = '$error');
          })
          .whenComplete(() {
            if (mounted) _load();
          }),
    );
  }

  Future<void> _limitReport(StoredReport report) async {
    final input = TextEditingController(
      text: report.tokenLimit == 0 ? '' : '${report.tokenLimit}',
    );
    try {
      final value = await showDialog<int>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('本次报告 token 上限'),
          content: TextField(
            controller: input,
            keyboardType: TextInputType.number,
            decoration: const InputDecoration(hintText: '非负整数，留空不限'),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () {
                final n = input.text.trim().isEmpty
                    ? 0
                    : int.tryParse(input.text.trim());
                if (n != null && n >= 0 && n <= 1000000000000) {
                  Navigator.pop(context, n);
                }
              },
              child: const Text('保存'),
            ),
          ],
        ),
      );
      if (value != null) {
        await widget.controller.store.customStatement(
          'UPDATE reports SET token_limit=? WHERE id=?',
          [value, report.id],
        );
        await _load();
      }
    } finally {
      input.dispose();
    }
  }

  @override
  Widget build(BuildContext context) {
    final controller = widget.controller,
        locked = _working || controller.busy || controller.preparing;
    return PaperPage(
      appBar: AppBar(
        title: const Text('深度拆书报告'),
        actions: [
          IconButton(
            tooltip: '刷新报告',
            onPressed: _load,
            icon: const Icon(Icons.refresh),
          ),
        ],
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 900),
                child: ListView(
                  padding: const EdgeInsets.all(20),
                  children: [
                    const PaperSectionTitle('报告方向'),
                    const Text('选择要整理的主题。报告使用本书已解析的资料，遵循当前防剧透范围。'),
                    const SizedBox(height: 12),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        for (final preset in reportDirections)
                          FilterChip(
                            label: Text(preset),
                            selected: _directions.contains(preset),
                            onSelected: locked
                                ? null
                                : (selected) => setState(() {
                                    if (selected) {
                                      _directions.add(preset);
                                    } else {
                                      _directions.remove(preset);
                                    }
                                  }),
                          ),
                      ],
                    ),
                    const SizedBox(height: 12),
                    TextField(
                      controller: _focus,
                      enabled: !locked,
                      maxLength: 4000,
                      minLines: 2,
                      maxLines: 5,
                      decoration: const InputDecoration(
                        labelText: '本次报告关注方向',
                        hintText: '可补充希望讨论的人物、章节或问题',
                        border: OutlineInputBorder(),
                      ),
                    ),
                    TextField(
                      controller: _limit,
                      enabled: !locked,
                      keyboardType: TextInputType.number,
                      decoration: const InputDecoration(
                        labelText: '本次 token 上限，留空不限',
                        helperText: '按实际报告用量逐次检查；单个正在进行的请求可能超过剩余额度。失败与重试也计入。',
                      ),
                    ),
                    const SizedBox(height: 12),
                    FilledButton(
                      onPressed: locked ? null : _prepare,
                      child: const Text('在本地准备报告'),
                    ),
                    OutlinedButton(
                      key: const ValueKey('report-coverage-open'),
                      onPressed: locked
                          ? null
                          : () => Navigator.push<void>(
                              context,
                              MaterialPageRoute(
                                builder: (_) => ReportCoverageScreen(
                                  controller: controller,
                                  bookId: widget.bookId,
                                  scopeChanges: widget.scopeChanges,
                                ),
                              ),
                            ),
                      child: const Text('查看资料缺口'),
                    ),
                    if (controller.busy || controller.preparing) ...[
                      const LinearProgressIndicator(),
                      TextButton(
                        onPressed: () => controller.pause(immediately: true),
                        child: const Text('立即暂停报告'),
                      ),
                    ],
                    if (controller.notice.isNotEmpty) Text(controller.notice),
                    if (_error != null)
                      Text(
                        _error!,
                        style: TextStyle(
                          color: Theme.of(context).colorScheme.error,
                        ),
                      ),
                    if (_reports.isNotEmpty) const PaperSectionTitle('报告记录'),
                    for (final report in _reports)
                      Card(
                        child: Padding(
                          padding: const EdgeInsets.all(16),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                '报告 #${report.id} · ${reportStatus(report.status)}',
                                style: Theme.of(context).textTheme.titleMedium,
                              ),
                              Text(report.focus),
                              Text(report.created),
                              Text(
                                '资料 ${_progress[report.id]?.materials ?? 0} 段 · 汇总步骤 ${_progress[report.id]?.complete ?? 0}/${_progress[report.id]?.nodes ?? 0}',
                              ),
                              Text(
                                '本次上限：${report.tokenLimit == 0 ? '不限' : '${report.tokenLimit} token'}',
                              ),
                              if (report.prepared &&
                                  report.status != 'complete')
                                Text(
                                  '全部步骤预计最多还需 ${(_progress[report.id]?.nodes ?? 0) - (_progress[report.id]?.complete ?? 0)} 次请求（不含重试）；输出上限和输入用量取决于所选模型，实际账单以接口为准。',
                                ),
                              if (_estimates[report.id]
                                  case final estimate?) ...[
                                Text(
                                  '剩余报告输入约 ${estimate.input.low}–${estimate.input.high} token · 输出约 ${estimate.output.low}–${estimate.output.high} token',
                                  key: ValueKey('report-estimate-${report.id}'),
                                ),
                                Text(
                                  '${estimate.requests} 次剩余请求，${estimate.complete}/${estimate.nodes} 步已完成；每次输出上限 ${estimate.outputLimit}。${estimate.unknownChildren} 份未来下层报告尚未知，采用宽范围。',
                                ),
                                Text(
                                  estimate.approximateCost == null
                                      ? '未设置所选报告模型的匹配单价，不估费用。'
                                      : '剩余报告费用约 ${estimate.approximateCost!.display}',
                                ),
                                const Text(
                                  '本地通用 UTF-8 文本近似，已计入各层重复提示词与汇总输入，不是模型分词器或账单保证。重试与备用接口额外计费；仅估算，不请求 AI。',
                                ),
                              ],
                              if (report.error.isNotEmpty) Text(report.error),
                              Wrap(
                                spacing: 8,
                                runSpacing: 8,
                                children: [
                                  if (report.prepared &&
                                      report.status != 'stale')
                                    TextButton(
                                      key: ValueKey(
                                        'report-estimate-refresh-${report.id}',
                                      ),
                                      onPressed: locked
                                          ? null
                                          : () => _estimate(report),
                                      child: const Text('估算报告用量（不请求 AI）'),
                                    ),
                                  if (report.prepared &&
                                      ![
                                        'stale',
                                        'complete',
                                      ].contains(report.status))
                                    FilledButton(
                                      onPressed: locked
                                          ? null
                                          : () => _start(report),
                                      child: const Text('开始／手动继续'),
                                    ),
                                  if (report.prepared &&
                                      report.status != 'stale')
                                    TextButton(
                                      onPressed: locked
                                          ? null
                                          : () => _limitReport(report),
                                      child: const Text('调整本次上限'),
                                    ),
                                  TextButton(
                                    onPressed: () => Navigator.push<void>(
                                      context,
                                      MaterialPageRoute(
                                        builder: (_) => ReportResultsPage(
                                          controller: controller,
                                          reportId: report.id,
                                          scopeChanges: widget.scopeChanges,
                                          onSource: widget.onSource,
                                        ),
                                      ),
                                    ),
                                    child: const Text('查看报告与导出'),
                                  ),
                                ],
                              ),
                            ],
                          ),
                        ),
                      ),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        TextButton(
                          onPressed: _previous.isEmpty
                              ? null
                              : () {
                                  _before = _previous.removeLast();
                                  _load();
                                },
                          child: const Text('上一页'),
                        ),
                        TextButton(
                          onPressed: _reports.length < 20
                              ? null
                              : () {
                                  _previous.add(_before);
                                  _before = _reports.last.id;
                                  _load();
                                },
                          child: const Text('下一页'),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
    );
  }
}

class ReportResultsPage extends StatefulWidget {
  const ReportResultsPage({
    super.key,
    required this.controller,
    required this.reportId,
    this.nodeId,
    this.scopeChanges,
    this.onSource,
    this.spoilersAcknowledged = false,
    this.saveFile = saveGeneratedFile,
  });
  final ReportController controller;
  final int reportId;
  final int? nodeId;
  final Listenable? scopeChanges;
  final ValueChanged<SourceSelection>? onSource;
  final bool spoilersAcknowledged;
  final Future<bool> Function(File) saveFile;
  @override
  State<ReportResultsPage> createState() => _ReportResultsPageState();
}

class _ReportItem {
  _ReportItem(this.node, this.version, this.inputs);
  final ReportNode node;
  final ReportVersion? version;
  final List<SourceSelection> inputs;
}

class _ReportResultsPageState extends State<ReportResultsPage>
    with WidgetsBindingObserver {
  StoredReport? _report;
  List<_ReportItem> _items = [];
  bool _allowed = false, _loading = true, _exporting = false, _more = false;
  bool _spoilersAcknowledged = false, _canAcknowledge = false;
  String? _error;
  int _epoch = 0;
  Timer? _refresh;
  int _offset = 0;
  ReportExportJob? _exportJob;
  StreamSubscription<Set<(String, int)>>? _exportCleanupSubscription;
  bool _exportCancelled = false;
  bool _loadingContent = false, _reloadRequested = false;
  void _cancelExport() {
    _exportCancelled = true;
    _exportJob?.cancel();
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    widget.controller.addListener(_changed);
    widget.scopeChanges?.addListener(_scopeChanged);
    _exportCleanupSubscription = widget.controller.store.generatedRemovals
        .listen((removed) {
          if (removed.any(
            (key) => key.$1 == 'report_version' || key.$1 == 'analysis_output',
          )) {
            _cancelExport();
          }
        });
    _spoilersAcknowledged = widget.spoilersAcknowledged;
    _load();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (Theme.of(context).platform == TargetPlatform.android &&
        state != AppLifecycleState.resumed) {
      _cancelExport();
      if (_spoilersAcknowledged) _scopeChanged();
    }
  }

  @override
  void dispose() {
    _epoch++;
    _cancelExport();
    unawaited(_exportCleanupSubscription?.cancel());
    _refresh?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    widget.controller.removeListener(_changed);
    widget.scopeChanges?.removeListener(_scopeChanged);
    super.dispose();
  }

  void _scopeChanged() {
    _epoch++;
    _cancelExport();
    setState(() {
      _spoilersAcknowledged = false;
      _canAcknowledge = false;
      _allowed = false;
      _items = [];
    });
    _refresh?.cancel();
    _refresh = Timer(const Duration(milliseconds: 120), () {
      _refresh = null;
      _load();
    });
  }

  void _changed() {
    if (!mounted) return;
    setState(() {});
    _refresh ??= Timer(const Duration(milliseconds: 500), () {
      _refresh = null;
      _load();
    });
  }

  Future<void> _load() async {
    if (_loadingContent) {
      _reloadRequested = true;
      return;
    }
    _loadingContent = true;
    final epoch = ++_epoch, store = widget.controller.store;
    StoredReport? candidate;
    try {
      final report = await store.report(widget.reportId);
      if (report == null) throw StateError('报告已移除');
      candidate = report;
      final items = <_ReportItem>[];
      var hidden = false, scanned = 0;
      if (widget.nodeId == null) {
        final rows = await store
            .customSelect(
              'SELECT * FROM report_nodes WHERE report_id=? ORDER BY level DESC,ordinal LIMIT 20 OFFSET ?',
              variables: [Variable(report.id), Variable(_offset)],
            )
            .get();
        scanned = rows.length;
        final allowed = await widget.controller.readableNodes(report, [
          for (final row in rows) row.read<int>('id'),
        ], spoilersAcknowledged: _spoilersAcknowledged);
        for (final row in rows) {
          final node = ReportNode(row);
          if (!allowed.contains(node.id)) {
            hidden = true;
            continue;
          }
          items.add(
            _ReportItem(
              node,
              await store.reportVersion(node.id),
              await _sources(node),
            ),
          );
        }
      } else {
        final row = await store
            .customSelect(
              'SELECT * FROM report_nodes WHERE report_id=? AND id=?',
              variables: [Variable(report.id), Variable(widget.nodeId!)],
            )
            .getSingle();
        final node = ReportNode(row);
        await widget.controller.validateForReading(
          report,
          nodeId: node.id,
          spoilersAcknowledged: _spoilersAcknowledged,
        );
        final sources = await _sources(node);
        final versions = await store
            .customSelect(
              'SELECT * FROM report_versions WHERE node_id=? ORDER BY id DESC LIMIT 20 OFFSET ?',
              variables: [Variable(node.id), Variable(_offset)],
            )
            .get();
        scanned = versions.length;
        for (final version in versions) {
          items.add(_ReportItem(node, ReportVersion(version), sources));
        }
      }
      if (mounted && epoch == _epoch) {
        setState(() {
          _report = report;
          _items = items;
          _allowed = items.isNotEmpty || !hidden;
          _canAcknowledge = hidden;
          _loading = false;
          _more = scanned == 20;
          _error = null;
        });
      }
    } catch (error) {
      if (mounted && epoch == _epoch) {
        setState(() {
          _items = [];
          _report = candidate;
          _allowed = false;
          _canAcknowledge = error is ReportSpoilerRestriction;
          _loading = false;
          _error = '$error';
        });
      }
    } finally {
      _loadingContent = false;
      if (_reloadRequested && mounted) {
        _reloadRequested = false;
        unawaited(_load());
      }
    }
  }

  Future<void> _acknowledgeSpoilers() async {
    final epoch = _epoch;
    final approved = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('查看完整报告（含剧透）'),
        content: const Text(
          '报告可能包含未读情节、结局和人物关系。确认后仅在本次报告页面允许查看和导出已有内容，不会标记正文已读，也不会启动 AI。离开报告后恢复防剧透。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('我已了解，查看报告'),
          ),
        ],
      ),
    );
    if (approved != true || !mounted || epoch != _epoch) return;
    setState(() {
      _spoilersAcknowledged = true;
      _offset = 0;
    });
    await _load();
  }

  Future<List<SourceSelection>> _sources(ReportNode node) async {
    if (node.level != 0) return const [];
    final rows = await widget.controller.store
        .customSelect(
          'SELECT output_id FROM report_inputs WHERE node_id=? ORDER BY ordinal',
          variables: [Variable(node.id)],
        )
        .get();
    return [
      for (final row in rows)
        (await widget.controller.material(row.read<int>('output_id'))).source,
    ];
  }

  Future<void> _export(bool pdf, {bool full = false}) async {
    if (_exporting || _report == null) return;
    if (full && !_spoilersAcknowledged) return;
    var details = false;
    final approved = await showDialog<bool>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, setDialogState) => AlertDialog(
          title: Text(
            '导出${full ? '完整报告（含剧透）' : '当前允许范围'} ${pdf ? 'PDF' : 'Markdown'}',
          ),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                full
                    ? '默认只导出总报告；可包含已完成的分节分析。本次完整报告可能含范围外内容和剧透。'
                    : '默认只导出当前允许范围内最高层的安全分节；含后文的上层总摘要会排除。可包含其他允许的已完成分节。',
              ),
              const Text('导出后是独立文件，不再随本书防剧透或过滤设置变化。'),
              CheckboxListTile(
                value: details,
                onChanged: (v) => setDialogState(() => details = v!),
                title: const Text('包含已完成分节分析'),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('生成导出文件'),
            ),
          ],
        ),
      ),
    );
    if (approved != true || !mounted) return;
    if (full && !_spoilersAcknowledged) return;
    setState(() {
      _exporting = true;
      _exportCancelled = false;
      _error = null;
    });
    Directory? work;
    try {
      work = await Directory.systemTemp.createTemp('bandu-report-');
      final report = (await widget.controller.store.report(widget.reportId))!;
      final snapshot = await snapshotReport(
        widget.controller,
        report,
        work,
        details: details,
        pdf: pdf,
        spoilersAcknowledged: full && _spoilersAcknowledged,
        currentScopeOnly: !full,
        cancelled: () => _exportCancelled || !mounted,
      );
      final job = _exportJob = ReportExportJob();
      if (_exportCancelled || !mounted) throw StateError('导出已取消');
      final output = await job.run(
        snapshot,
        File(p.join(work.path, 'report-${report.id}.${pdf ? 'pdf' : 'md'}')),
        pdf: pdf,
      );
      await validateReportSnapshot(
        widget.controller,
        (await widget.controller.store.report(report.id))!,
        snapshot,
        currentScopeOnly: !full,
        spoilersAcknowledged: full && _spoilersAcknowledged,
        cancelled: () => _exportCancelled || !mounted,
      );
      if (!mounted || _exportCancelled) return;
      final saved = await widget.saveFile(output);
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(saved ? '报告已保存' : '已取消保存')));
      }
    } catch (error) {
      if (mounted) setState(() => _error = '$error');
    } finally {
      _exportJob = null;
      try {
        if (work != null) await work.delete(recursive: true);
      } catch (_) {}
      if (mounted) setState(() => _exporting = false);
    }
  }

  @override
  Widget build(BuildContext context) => PaperPage(
    appBar: AppBar(
      title: Text(
        widget.nodeId == null ? '报告内容与导出' : '分节 #${widget.nodeId} · 历史版本',
      ),
      actions: [
        IconButton(
          tooltip: '刷新报告内容',
          onPressed: _load,
          icon: const Icon(Icons.refresh),
        ),
      ],
    ),
    body: _loading
        ? const Center(child: CircularProgressIndicator())
        : Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 960),
              child: ListView(
                padding: const EdgeInsets.all(20),
                children: [
                  if (_error != null)
                    Text(
                      _error!,
                      style: TextStyle(
                        color: Theme.of(context).colorScheme.error,
                      ),
                    ),
                  if (!_allowed)
                    const Text(
                      '报告资料不在当前允许范围内或已过期。打开历史不会扩大已读范围；请回到对应阅读位置，或按当前过滤规则手动重新准备。',
                    ),
                  if (_canAcknowledge)
                    const Text('部分分节及其上层总结含范围外资料，已隐藏。仅显示当前允许的分节。'),
                  if (_canAcknowledge)
                    TextButton(
                      onPressed: _acknowledgeSpoilers,
                      child: const Text('查看完整报告（含剧透）'),
                    ),
                  if (_allowed && _spoilersAcknowledged)
                    const Text('已临时允许本报告剧透；正文的已读范围与伴读设置保持原样。'),
                  if (_allowed) ...[
                    const Text(
                      '报告属于 AI 解读，可能误读。分节保存其原文或下层报告的出处；推测需要继续阅读验证，资料不足时不能视为完整全书结论。',
                    ),
                    if (widget.nodeId == null)
                      Wrap(
                        spacing: 8,
                        children: [
                          TextButton(
                            onPressed: _exporting ? null : () => _export(false),
                            child: const Text('导出当前允许范围 Markdown'),
                          ),
                          TextButton(
                            onPressed: _exporting ? null : () => _export(true),
                            child: const Text('导出当前允许范围 PDF'),
                          ),
                          if (_spoilersAcknowledged)
                            TextButton(
                              onPressed: _exporting
                                  ? null
                                  : () => _export(false, full: true),
                              child: const Text('导出完整报告 Markdown（含剧透）'),
                            ),
                          if (_spoilersAcknowledged)
                            TextButton(
                              onPressed: _exporting
                                  ? null
                                  : () => _export(true, full: true),
                              child: const Text('导出完整报告 PDF（含剧透）'),
                            ),
                        ],
                      ),
                    if (_exporting)
                      Row(
                        children: [
                          const Expanded(child: LinearProgressIndicator()),
                          TextButton(
                            onPressed: _cancelExport,
                            child: const Text('取消导出'),
                          ),
                        ],
                      ),
                    for (final item in _items)
                      Card(
                        child: Padding(
                          padding: const EdgeInsets.all(16),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                '分节 #${item.node.id} · 第 ${item.node.level + 1} 层 · ${reportStatus(item.node.status)}',
                              ),
                              if (item.version != null) ...[
                                Text(
                                  '版本 #${item.version!.id} · ${reportStatus(item.version!.status)}',
                                ),
                                if (item.version!.status == 'complete') ...[
                                  SelectableText(
                                    item.version!.parsed['brief'] as String,
                                  ),
                                  for (final section in StructuredReport.parse(
                                    jsonEncode(item.version!.parsed),
                                    4,
                                  ).sections) ...[
                                    const SizedBox(height: 12),
                                    Text(
                                      '${section.heading}${section.inferred ? '（分析／推测）' : ''}',
                                      style: Theme.of(context)
                                          .textTheme
                                          .titleSmall,
                                    ),
                                    SelectableText(section.body),
                                    Text(
                                      '本节输入资料编号：${section.references.join('、')}',
                                    ),
                                  ],
                                ] else ...[
                                  if (item.version!.content.isNotEmpty)
                                    AiMarkdown(data: item.version!.content),
                                  if (item.version!.error.isNotEmpty)
                                    Text(item.version!.error),
                                ],
                              ] else
                                const Text('尚未生成此节'),
                              for (var i = 0; i < item.inputs.length; i++)
                                ExpansionTile(
                                  title: Text(
                                    '输入 ${i + 1} · 原文 [${item.inputs[i].start},${item.inputs[i].end})',
                                  ),
                                  children: [
                                    SelectableText(item.inputs[i].displayText),
                                    if (widget.onSource != null)
                                      TextButton(
                                        onPressed: () =>
                                            widget.onSource!(item.inputs[i]),
                                        child: const Text('回到原文'),
                                      ),
                                  ],
                                ),
                              if (item.node.level > 0)
                                TextButton(
                                  onPressed: () async {
                                    final children = await widget
                                        .controller
                                        .store
                                        .customSelect(
                                          'SELECT child_id FROM report_edges WHERE parent_id=? ORDER BY ordinal',
                                          variables: [Variable(item.node.id)],
                                        )
                                        .get();
                                    if (!context.mounted) return;
                                    await showDialog<void>(
                                      context: context,
                                      builder: (context) => AlertDialog(
                                        title: const Text('对应下层分节'),
                                        content: Text(
                                          [
                                            for (
                                              var i = 0;
                                              i < children.length;
                                              i++
                                            )
                                              '输入 ${i + 1} → 分节 #${children[i].read<int>('child_id')}',
                                          ].join('\n'),
                                        ),
                                        actions: [
                                          TextButton(
                                            onPressed: () =>
                                                Navigator.pop(context),
                                            child: const Text('关闭'),
                                          ),
                                        ],
                                      ),
                                    );
                                  },
                                  child: const Text('查看下层资料编号'),
                                ),
                              if (widget.nodeId == null && item.version != null)
                                TextButton(
                                  onPressed: () => Navigator.push<void>(
                                    context,
                                    MaterialPageRoute(
                                      builder: (_) => ReportResultsPage(
                                        controller: widget.controller,
                                        reportId: widget.reportId,
                                        nodeId: item.node.id,
                                        spoilersAcknowledged:
                                            _spoilersAcknowledged,
                                        scopeChanges: widget.scopeChanges,
                                        onSource: widget.onSource,
                                      ),
                                    ),
                                  ),
                                  child: const Text('此节历史版本'),
                                ),
                            ],
                          ),
                        ),
                      ),
                  ],
                  if (_report != null && (_allowed || _canAcknowledge))
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        TextButton(
                          onPressed: _offset == 0
                              ? null
                              : () {
                                  _offset = (_offset - 20).clamp(0, 1 << 30);
                                  _load();
                                },
                          child: const Text('上一页'),
                        ),
                        TextButton(
                          onPressed: !_more
                              ? null
                              : () {
                                  _offset += 20;
                                  _load();
                                },
                          child: const Text('下一页'),
                        ),
                      ],
                    ),
                ],
              ),
            ),
          ),
  );
}
