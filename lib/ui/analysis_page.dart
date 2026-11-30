import 'dart:async';

import 'package:flutter/material.dart';

import 'paper_page.dart';

import '../analysis/controller.dart';
import '../analysis/estimate.dart';
import '../analysis/job_progress.dart';
import '../data/reader_store.dart';

class AnalysisPage extends StatefulWidget {
  const AnalysisPage({
    super.key,
    required this.controller,
    required this.bookId,
    required this.onResults,
  });
  final AnalysisController controller;
  final int bookId;
  final void Function(StoredAnalysisJob) onResults;
  @override
  State<AnalysisPage> createState() => _AnalysisPageState();
}

class _AnalysisPageState extends State<AnalysisPage> {
  final _focus = TextEditingController(), _limit = TextEditingController();
  String _mode = 'asRead';
  String? _error;
  bool _working = false, _loaded = false;
  int _done = 0, _total = 0;
  AnalysisEstimate? _estimate;
  List<StoredAnalysisJob> _jobs = [];
  int? _before;
  final _previous = <int?>[];
  Map<int, AnalysisJobProgress> _progress = {};
  int? _progressJobId;
  StoredAnalysisJob? _activeProgressJob;
  int _epoch = 0;
  Timer? _refresh;
  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_changed);
    _load(initial: true);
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

  Future<void> _load({bool initial = false}) async {
    final epoch = ++_epoch;
    try {
      final options = await widget.controller.store.analysisOptions(
            widget.bookId,
          ),
          jobs = await widget.controller.store.analysisJobs(
            widget.bookId,
            before: _before,
          );
      final controller = widget.controller, store = controller.store;
      final selected =
          jobs.where((job) => job.id == _progressJobId).firstOrNull ??
          jobs.firstOrNull;
      final activeId = !controller.busy
          ? null
          : controller.startingJobId ??
                (controller.activeBookId == widget.bookId
                    ? controller.activeJobId
                    : null);
      final active = activeId == null
          ? null
          : await store.analysisJob(activeId);
      // Aggregate at most the active job and the selected historical job.
      // A long library's other nineteen cards never trigger ledger scans.
      final progress = <int, AnalysisJobProgress>{};
      for (final job in [
        ?selected,
        if (active != null && active.bookId == widget.bookId) active,
      ]) {
        if (!progress.containsKey(job.id)) {
          progress[job.id] = await loadAnalysisJobProgress(store, job);
        }
      }
      if (!mounted || epoch != _epoch) return;
      setState(() {
        _jobs = jobs;
        _progress = progress;
        _activeProgressJob = active?.bookId == widget.bookId ? active : null;
        _loaded = true;
        if (initial) {
          _mode = options.mode;
          _focus.text = options.focus;
        }
      });
    } catch (error) {
      if (mounted && epoch == _epoch) setState(() => _error = '$error');
    } finally {
      if (mounted &&
          epoch == _epoch &&
          (widget.controller.preparing ||
              widget.controller.startingJobId != null ||
              _progress.values.any(
                (value) =>
                    value.runningSegments > 0 ||
                    value.usage.pendingAttempts > 0,
              ))) {
        _refresh ??= Timer(const Duration(milliseconds: 500), () {
          _refresh = null;
          _load();
        });
      }
    }
  }

  Future<void> _action(Future<void> Function() action) async {
    setState(() {
      _working = true;
      _error = null;
    });
    try {
      await action();
    } catch (error) {
      if (mounted) setState(() => _error = '$error');
    } finally {
      if (mounted) {
        setState(() => _working = false);
        await _load();
      }
    }
  }

  Future<void> _save() async {
    await widget.controller.store.saveAnalysisOptions(
      widget.bookId,
      _mode,
      _focus.text.trim(),
    );
    _estimate = null;
  }

  Future<void> _estimateBook() => _action(() async {
    await _save();
    final value = await widget.controller.estimate(
      widget.bookId,
      onProgress: (done, total) {
        if (mounted) {
          setState(() {
            _done = done;
            _total = total;
          });
        }
      },
    );
    if (mounted) setState(() => _estimate = value);
  });
  Future<void> _prepare() => _action(() async {
    final limit = int.tryParse(_limit.text.trim());
    if (_limit.text.trim().isNotEmpty &&
        (limit == null || limit < 0 || limit > 1000000000000)) {
      throw const FormatException('本次上限请输入非负整数，留空表示不限');
    }
    final estimate = _estimate!;
    final jobId = await widget.controller.prepare(
      estimate,
      mode: _mode,
      tokenLimit: limit ?? 0,
    );
    if (mounted) {
      setState(() {
        _estimate = null;
        _progressJobId = jobId;
      });
    }
  });
  void _start(StoredAnalysisJob job, {bool retry = false}) {
    setState(() {
      _error = null;
      _progressJobId = job.id;
    });
    unawaited(
      widget.controller
          .start(job.id, retryFailed: retry)
          .catchError((Object error) {
            if (mounted) setState(() => _error = '$error');
          })
          .whenComplete(() {
            if (mounted) _load();
          }),
    );
  }

  Widget _jobProgress(StoredAnalysisJob job, AnalysisJobProgress progress) {
    final usage = progress.usage;
    final input = progress.remainingInput, output = progress.remainingOutput;
    return Column(
      key: ValueKey(('analysis-job-progress', job.id)),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SizedBox(height: 8),
        const Text('本任务进度与用量'),
        Text(
          !progress.valid
              ? '依据已变化，历史完成记录不作为当前有效章节进度。'
              : !progress.prepared
              ? '准备未完成：已写入 ${progress.segments} / ${progress.plannedSegments} 个计划分段，暂不认定整章完成。'
              : progress.totalChapters == 0
              ? '没有可统计的章节划分，按分段展示完成情况。'
              : '已完成章节 ${progress.completedChapters} / ${progress.totalChapters} 章；另有 ${progress.partialChapters} 章仅完成部分片段。',
          key: ValueKey(('analysis-job-chapters', job.id)),
        ),
        Text(
          '${progress.valid ? '已完成' : '历史已处理'} ${progress.completeSegments + progress.skippedSegments} / ${progress.plannedSegments} 段：有效解析 ${progress.completeSegments} 段、过滤跳过 ${progress.skippedSegments} 段（有效解析中复用 ${progress.reusedSegments} 段）；失败 ${progress.failedSegments} 段，生成中 ${progress.runningSegments} 段。',
          key: ValueKey(('analysis-job-segments', job.id)),
        ),
        const Text('整章完成按当前任务的原文范围完整覆盖统计，包含过滤跳过；部分片段不算整章解析完成。'),
        Text(
          '已用：接口已报告 ${usage.reportedTokens} token（${usage.reportedAttempts} 次尝试）。',
          key: ValueKey(('analysis-job-reported', job.id)),
        ),
        if (usage.inputReportedAttempts > 0 || usage.outputReportedAttempts > 0)
          Text(
            '接口已报告输入 ${usage.reportedInputTokens} token（${usage.inputReportedAttempts} 次）、输出 ${usage.reportedOutputTokens} token（${usage.outputReportedAttempts} 次）；未报告的分项不按零计算。',
          ),
        Text(
          '未报告总量 ${usage.unknownAttempts} 次：本地文本粗估 ${usage.estimatedTextMin}–${usage.estimatedTextMax} token；其中 ${usage.pendingAttempts} 次仍在生成，用量尚未结算。',
          key: ValueKey(('analysis-job-unreported', job.id)),
        ),
        Text(
          '本任务 ${usage.calls} 次调用、${usage.attempts} 次尝试；失败 ${progress.failedAttempts}、重试转出 ${progress.retriedAttempts}、取消 ${progress.cancelledAttempts}、中断 ${progress.interruptedAttempts} 次。失败或取消也可能已消耗用量。',
          key: ValueKey(('analysis-job-attempts', job.id)),
        ),
        if (input != null && output != null) ...[
          Text(
            '剩余预估：输入约 ${input.low}–${input.high} token；输出约 ${output.low}–${output.high} token（尚未完成 ${progress.unfinishedRequests} 段）。',
            key: ValueKey(('analysis-job-remaining', job.id)),
          ),
          const Text(
            '按创建任务时各请求的平均预算与未完成段数粗估，各段实际长度可能不同；复用和过滤跳过不新增请求，额外重试与深度报告另计。',
          ),
          if (progress.runningSegments > 0)
            const Text('生成中的片段按整段预算计入剩余，已用与剩余可能重叠，不能直接相加。'),
          if (progress.failedSegments > 0)
            const Text('失败分段的剩余预算按各一次手动重试估算，不会因此自动重试。'),
          if (job.mode == 'asRead')
            const Text('剩余包含尚未读到的计划片段；需后续阅读允许后才可执行，估算不扩大权限。'),
        ] else
          Text(
            '剩余预估不可用：${progress.remainingUnavailableReason ?? '缺少有效的原始估算'}',
            key: ValueKey(('analysis-job-remaining', job.id)),
          ),
      ],
    );
  }

  Future<void> _editLimit(StoredAnalysisJob job) async {
    var input = job.tokenLimit == 0 ? '' : '${job.tokenLimit}';
    String? error;
    {
      final limit = await showDialog<int>(
        context: context,
        builder: (context) => StatefulBuilder(
          builder: (context, setDialogState) => AlertDialog(
            title: const Text('调整本次解析上限'),
            content: TextFormField(
              key: const ValueKey('analysis-job-limit'),
              initialValue: input,
              onChanged: (value) => input = value,
              keyboardType: TextInputType.number,
              decoration: InputDecoration(
                labelText: 'token 上限，留空不限',
                errorText: error,
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed: () {
                  final value = input.trim().isEmpty
                      ? 0
                      : int.tryParse(input.trim());
                  if (value == null || value < 0 || value > 1000000000000) {
                    setDialogState(() => error = '请输入非负整数');
                    return;
                  }
                  Navigator.pop(context, value);
                },
                child: const Text('保存本次上限'),
              ),
            ],
          ),
        ),
      );
      if (limit != null && mounted) {
        await _action(
          () => widget.controller.store.setAnalysisJobLimit(job.id, limit),
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final controller = widget.controller,
        locked = _working || controller.busy || controller.preparing;
    return PaperPage(
      appBar: AppBar(
        title: const Text('本书小说解析'),
        actions: [
          IconButton(
            tooltip: '刷新',
            onPressed: () => _load(),
            icon: const Icon(Icons.refresh),
          ),
        ],
      ),
      body: !_loaded
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              padding: const EdgeInsets.all(20),
              children: [
                const PaperSectionTitle('解析范围'),
                const Text('资料保留原文出处。开启严格防剧透后，未读部分保持折叠。全文预解析不会改变阅读进度。'),
                const SizedBox(height: 16),
                DropdownButtonFormField<String>(
                  initialValue: _mode,
                  decoration: const InputDecoration(labelText: '导入后解析方式'),
                  items: const [
                    DropdownMenuItem(value: 'asRead', child: Text('随阅读解析（默认）')),
                    DropdownMenuItem(value: 'full', child: Text('全文预解析')),
                    DropdownMenuItem(value: 'none', child: Text('暂不解析')),
                  ],
                  onChanged: locked
                      ? null
                      : (value) => setState(() {
                          _mode = value!;
                          _estimate = null;
                        }),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: _focus,
                  enabled: !locked,
                  maxLength: 4000,
                  minLines: 2,
                  maxLines: 5,
                  decoration: const InputDecoration(
                    labelText: '本书解析关注方向',
                    hintText: '例如：重点整理动物种族、能力和人物关系',
                  ),
                  onChanged: (_) => setState(() => _estimate = null),
                ),
                TextField(
                  controller: _limit,
                  enabled: !locked,
                  keyboardType: TextInputType.number,
                  decoration: const InputDecoration(
                    labelText: '本次解析 token 上限',
                    hintText: '留空不限制；与本书本轮额度同时生效',
                  ),
                ),
                const SizedBox(height: 12),
                const Text(
                  '上限在每次请求前检查，正在生成的一次请求可能超过剩余额度。接口不提供用量时会按本地文本估算计入。重新打开后可手动继续。',
                ),
                const SizedBox(height: 12),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    OutlinedButton(
                      onPressed: locked ? null : () => _action(_save),
                      child: const Text('保存解析偏好'),
                    ),
                    FilledButton(
                      onPressed: locked || _mode == 'none'
                          ? null
                          : _estimateBook,
                      child: const Text('本地统计与用量估算'),
                    ),
                    if (controller.preparing)
                      OutlinedButton(
                        onPressed: () => controller.pause(immediately: true),
                        child: const Text('取消准备'),
                      ),
                  ],
                ),
                if (controller.preparing) ...[
                  const SizedBox(height: 12),
                  LinearProgressIndicator(
                    value: _total == 0 ? null : _done / _total,
                  ),
                  Text('$_done / $_total 原文字符'),
                ],
                if (_estimate case final estimate?) ...[
                  const PaperSectionTitle('本地估算'),
                  Text(
                    '原文 ${estimate.rawUnits} 字符，过滤后 ${estimate.visibleUnits} 字符；${estimate.source.chapters} 章，${estimate.requests} 次分段请求。',
                  ),
                  Text(
                    '输入约 ${estimate.input.low}–${estimate.input.high} token；输出约 ${estimate.output.low}–${estimate.output.high} token。',
                  ),
                  Text(
                    '合计约 ${estimate.total.low}–${estimate.total.high} token。${estimate.model.isEmpty ? '尚未选择模型，使用通用估算。' : '模型：${estimate.model}。'}',
                  ),
                  const Text(
                    '这是 UTF-8 文本经验估算，不是精确分词或账单；实际用量以接口为准，重试和深度报告另计。统计不调用 AI。',
                  ),
                  if (estimate.approximateCost case final cost?)
                    Text('按本次手填单价估算：${cost.display}。金额沿用 token 粗估范围，重试与深度报告另计。')
                  else
                    const Text('本次模型未配置适用单价，暂不显示金额估算。'),
                  if (_mode == 'asRead')
                    const Text('随阅读模式只解析完整读过的分段；以上数字按整本书最终全部解析估算。'),
                  FilledButton(
                    onPressed: locked ? null : _prepare,
                    child: const Text('创建解析任务（暂不请求 AI）'),
                  ),
                ],
                if (controller.activeBookId == widget.bookId ||
                    controller.preparing) ...[
                  const Divider(height: 30),
                  Text(controller.notice),
                  if (controller.busy)
                    Wrap(
                      spacing: 8,
                      children: [
                        OutlinedButton(
                          onPressed: () => controller.pause(),
                          child: const Text('本段结束后暂停'),
                        ),
                        OutlinedButton(
                          onPressed: () => controller.pause(immediately: true),
                          child: const Text('立即暂停'),
                        ),
                      ],
                    ),
                ],
                if (_error != null)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 12),
                    child: Text(
                      _error!,
                      style: TextStyle(
                        color: Theme.of(context).colorScheme.error,
                      ),
                    ),
                  ),
                const PaperSectionTitle('解析任务与历史'),
                if (_activeProgressJob case final active?)
                  if (!_jobs.any((job) => job.id == active.id) &&
                      _progress[active.id] != null)
                    Card(
                      child: Padding(
                        padding: const EdgeInsets.all(12),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text('正在执行的任务 #${active.id}（当前历史页之外）'),
                            _jobProgress(active, _progress[active.id]!),
                          ],
                        ),
                      ),
                    ),
                if (_jobs.isEmpty)
                  const Padding(
                    padding: EdgeInsets.all(12),
                    child: Text('还没有解析任务。先进行本地估算，再决定是否开始。'),
                  ),
                for (final job in _jobs)
                  Card(
                    child: Padding(
                      padding: const EdgeInsets.all(12),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            '#${job.id} · ${job.mode == 'full' ? '全文预解析' : '随阅读解析'} · ${_stateLabel(job.status)}',
                          ),
                          Text(
                            '${job.totalSegments} 段 · 本次上限 ${job.tokenLimit == 0 ? '不限' : job.tokenLimit} token',
                          ),
                          if (_progress[job.id] case final progress?)
                            _jobProgress(job, progress)
                          else
                            TextButton(
                              key: ValueKey((
                                'analysis-job-progress-open',
                                job.id,
                              )),
                              onPressed: () {
                                _progressJobId = job.id;
                                _load();
                              },
                              child: const Text('查看本任务进度与用量'),
                            ),
                          if (job.error.isNotEmpty) Text(job.error),
                          Wrap(
                            spacing: 8,
                            children: [
                              TextButton(
                                onPressed: () => widget.onResults(job),
                                child: const Text('查看资料与旧版本'),
                              ),
                              if (job.prepared &&
                                  !['stale', 'complete'].contains(job.status))
                                TextButton(
                                  onPressed: locked ? null : () => _start(job),
                                  child: const Text('开始 / 继续'),
                                ),
                              if (job.prepared && job.status != 'stale')
                                TextButton(
                                  onPressed: locked
                                      ? null
                                      : () => _start(job, retry: true),
                                  child: const Text('重试失败分段'),
                                ),
                              if (job.prepared &&
                                  [
                                    'paused',
                                    'waiting',
                                    'failed',
                                  ].contains(job.status))
                                TextButton(
                                  onPressed: locked
                                      ? null
                                      : () => _editLimit(job),
                                  child: const Text('调整本次上限'),
                                ),
                            ],
                          ),
                        ],
                      ),
                    ),
                  ),
                Wrap(
                  spacing: 12,
                  children: [
                    if (_previous.isNotEmpty)
                      TextButton(
                        onPressed: () {
                          _before = _previous.removeLast();
                          _load();
                        },
                        child: const Text('较新任务'),
                      ),
                    if (_jobs.length == 20)
                      TextButton(
                        onPressed: () {
                          _previous.add(_before);
                          _before = _jobs.last.id;
                          _load();
                        },
                        child: const Text('更早任务'),
                      ),
                  ],
                ),
              ],
            ),
    );
  }
}

String _stateLabel(String state) => switch (state) {
  'preparing' => '准备中',
  'paused' => '已暂停',
  'waiting' => '等待阅读',
  'running' => '解析中',
  'complete' => '已完成',
  'failed' => '失败',
  'stale' => '依据已变化',
  _ => state,
};
