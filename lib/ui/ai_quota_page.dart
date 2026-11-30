import 'package:flutter/material.dart';

import 'paper_page.dart';

import '../ai/quota_policy.dart';
import '../ai/repository.dart';
import '../ai/usage_quota.dart';
import '../data/reader_store.dart';

class AiQuotaPage extends StatefulWidget {
  const AiQuotaPage({
    super.key,
    required this.repository,
    required this.bookId,
  });
  final AiRepository repository;
  final int bookId;
  @override
  State<AiQuotaPage> createState() => _AiQuotaPageState();
}

class _AiQuotaPageState extends State<AiQuotaPage> {
  final _limit = TextEditingController();
  final _scroll = ScrollController();
  AiQuotaMode _mode = AiQuotaMode.unlimited;
  AiQuotaCheck? _check;
  String? _error;
  String? _success;
  bool _busy = false;
  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _limit.dispose();
    _scroll.dispose();
    super.dispose();
  }

  void _revealOutcome() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _scroll.hasClients) {
        _scroll.jumpTo(_scroll.position.maxScrollExtent);
      }
    });
  }

  Future<void> _load() async {
    try {
      final check = await checkBookQuota(
        widget.repository.store,
        widget.bookId,
      );
      if (!mounted) return;
      setState(() {
        _check = check;
        _mode = check.policy.mode;
        _limit.text = check.policy.limit == 0 ? '' : '${check.policy.limit}';
        _error = null;
      });
    } catch (_) {
      if (mounted) setState(() => _error = '额度读取失败，请重试');
    }
  }

  Future<void> _save({bool reset = false}) async {
    setState(() {
      _success = null;
      _error = null;
    });
    final limit = int.tryParse(_limit.text.trim());
    if ((_mode != AiQuotaMode.unlimited && limit == null) ||
        (_limit.text.trim().isNotEmpty && limit == null)) {
      setState(() => _error = '请输入整数额度');
      _revealOutcome();
      return;
    }
    final policy = AiQuotaPolicy(mode: _mode, limit: limit ?? 0);
    try {
      policy.validate();
    } catch (e) {
      setState(() => _error = e is FormatException ? e.message : '额度无效');
      _revealOutcome();
      return;
    }
    if (reset) {
      final accepted = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('开始新的额度轮次？'),
          content: const Text('保留全部用量历史，从当前记录之后重新计入额度，并保存本页设置。已有请求进行中时不能重置。'),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('开始新一轮'),
            ),
          ],
        ),
      );
      if (!mounted || accepted != true) return;
    }
    setState(() {
      _busy = true;
      _error = null;
      _success = null;
    });
    try {
      final ai = widget.repository, store = ai.store;
      await store.transaction(() async {
        final book = (await store.bookVersion(widget.bookId)).currentBookId;
        final settings = await ai.settings(book);
        var afterId = settings.quota.afterAttemptId;
        if (reset) {
          if ((await store.usageTotals(
                bookId: book,
                filter: const AiUsageFilter(includeBookVersions: true),
              )).pendingAttempts >
              0) {
            throw StateError('本书仍有 AI 请求进行中，请结束后再开始新一轮');
          }
          afterId = await store.latestUsageId(
            bookId: book,
            includeBookVersions: true,
          );
        }
        await ai.saveSettings(
          book,
          settings.copyWith(
            quota: AiQuotaPolicy(
              mode: policy.mode,
              limit: policy.limit,
              afterAttemptId: afterId,
            ),
          ),
        );
      });
      await _load();
      if (mounted) {
        setState(() => _success = reset ? '新一轮额度已开始，历史保留' : '本书额度已保存');
      }
    } catch (e) {
      if (mounted) {
        setState(
          () => _error = e is StateError ? e.message.toString() : '额度保存失败，请重试',
        );
      }
    } finally {
      if (mounted) {
        setState(() => _busy = false);
        _revealOutcome();
      }
    }
  }

  @override
  Widget build(BuildContext context) => PaperPage(
    appBar: AppBar(title: const Text('本书 AI 额度')),
    body: ListView(
      controller: _scroll,
      padding: const EdgeInsets.all(16),
      children: [
        if (_error != null && _check == null)
          Text(_error!, key: const ValueKey('quota-error')),
        if (_check == null) ...[
          if (_error == null) const LinearProgressIndicator(),
          TextButton(onPressed: _load, child: const Text('重新读取')),
        ] else ...[
          const Text('额度合并本书所有保留原文版本；更新原书不会重置额度。'),
          const SizedBox(height: 8),
          Text('本轮接口报告 ${_check!.totals.reportedTokens} token'),
          Text(
            '未知记录文本估算 ${_check!.totals.estimatedTextMin}–${_check!.totals.estimatedTextMax} token',
          ),
          Text('额度计入 ${_check!.countedTokens} token（已报告＋未知估算上界）'),
          const SizedBox(height: 16),
          DropdownButtonFormField<AiQuotaMode>(
            key: ValueKey('quota-mode-${_mode.name}'),
            initialValue: _mode,
            decoration: const InputDecoration(labelText: '达到额度后'),
            isExpanded: true,
            items: const [
              DropdownMenuItem(
                value: AiQuotaMode.unlimited,
                child: Text('不限制（默认）'),
              ),
              DropdownMenuItem(
                value: AiQuotaMode.warn,
                child: Text('仅提醒，继续请求'),
              ),
              DropdownMenuItem(value: AiQuotaMode.pause, child: Text('暂停后续请求')),
            ],
            onChanged: _busy
                ? null
                : (v) {
                    if (v != null) setState(() => _mode = v);
                  },
          ),
          const SizedBox(height: 16),
          TextField(
            controller: _limit,
            key: const ValueKey('quota-limit'),
            enabled: !_busy,
            maxLength: 13,
            keyboardType: TextInputType.number,
            decoration: const InputDecoration(
              labelText: '本轮 token 额度',
              helperText: '不限制时可留空；其他模式须填正整数',
            ),
          ),
          const Text(
            '按本书全部 AI 任务及重试累计，不受用量页面的筛选影响。接口连接测试不占用本书额度。旧版未记录的消耗无法补计。',
          ),
          const SizedBox(height: 8),
          const Text(
            '发送前和重试前检查。进行中的请求可继续完成，因此可能超过额度；未知估算、未接收输出及服务商计费差异也会造成偏差。额度不是绝对账单上限。',
          ),
          const SizedBox(height: 16),
          FilledButton(
            key: const ValueKey('quota-save'),
            onPressed: _busy ? null : _save,
            child: const Text('保存本书额度'),
          ),
          if (_error != null)
            Semantics(
              liveRegion: true,
              child: Text(_error!, key: const ValueKey('quota-error')),
            ),
          if (_success != null)
            Semantics(
              liveRegion: true,
              child: Text(_success!, key: const ValueKey('quota-success')),
            ),
          TextButton(
            key: const ValueKey('quota-reset'),
            onPressed: _busy ? null : () => _save(reset: true),
            child: const Text('开始新一轮（保留历史）'),
          ),
          if (_busy) const LinearProgressIndicator(),
        ],
      ],
    ),
  );
}
