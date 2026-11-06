import 'package:flutter/material.dart';

import '../data/library_backup.dart';
import '../data/selective_restore.dart';

class SelectiveRestorePrepared {
  const SelectiveRestorePrepared(this.preview, this.review);
  final BackupPreview preview;
  final RestoreReview review;
}

Future<SelectiveRestorePrepared?> showSelectiveRestoreDialog(
  BuildContext context, {
  required SelectiveRestore service,
  required BackupPreview backup,
}) => showDialog<SelectiveRestorePrepared>(
  context: context,
  barrierDismissible: false,
  builder: (_) => SelectiveRestoreDialog(service: service, backup: backup),
);

/// Choices apply to a whole source family so old coordinates and references
/// never become detached from their immutable source versions.
class SelectiveRestoreDialog extends StatefulWidget {
  const SelectiveRestoreDialog({
    super.key,
    required this.service,
    required this.backup,
  });
  final SelectiveRestore service;
  final BackupPreview backup;

  @override
  State<SelectiveRestoreDialog> createState() => _SelectiveRestoreDialogState();
}

class _SelectiveRestoreDialogState extends State<SelectiveRestoreDialog> {
  static const _pageSize = 12;
  final _decisions = <int, RestoreDecision>{};
  RestoreCatalog? _catalog;
  RestoreReview? _review;
  var _page = 0;
  var _reviewPage = 0, _issuePage = 0;
  var _busy = true;
  var _replaceAcknowledged = false;
  var _cancelled = false;
  var _closeWhenStopped = false;
  var _message = '正在读取备份和本机书籍…';
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _cancelled = true;
    super.dispose();
  }

  bool get _stopped => _cancelled || !mounted;

  Future<void> _load() async {
    try {
      final catalog = await widget.service.catalog(
        widget.backup,
        cancelled: () => _stopped,
      );
      if (_stopped) return;
      setState(() => _catalog = catalog);
    } catch (error) {
      if (!_stopped) setState(() => _error = _failure(error));
    } finally {
      _finishOperation();
    }
  }

  String _failure(Object error) =>
      error is FormatException ? error.message : '操作未完成，请检查可用空间和文件权限。当前书库保留。';

  void _finishOperation() {
    if (!mounted) return;
    if (_closeWhenStopped) {
      Navigator.pop(context);
    } else {
      setState(() => _busy = false);
    }
  }

  void _cancel() {
    if (_busy) {
      setState(() {
        _cancelled = true;
        _closeWhenStopped = true;
        _message = '正在取消，等待当前文件处理结束…';
      });
    } else {
      Navigator.pop(context);
    }
  }

  void _change(RestoreFamily family, RestoreAction action) {
    setState(() {
      _review = null;
      _error = null;
      if (action == RestoreAction.skip) {
        _decisions.remove(family.id);
      } else {
        final previous = _decisions[family.id];
        _decisions[family.id] = RestoreDecision(
          familyId: family.id,
          action: action,
          targetFamilyId: action == RestoreAction.replace
              ? previous?.targetFamilyId
              : null,
        );
      }
    });
  }

  Future<void> _target(RestoreFamily family) async {
    final target = await showDialog<RestoreFamily>(
      context: context,
      builder: (_) => _RestoreTargetDialog(
        families: _catalog!.local,
        selected: _decisions[family.id]?.targetFamilyId,
      ),
    );
    if (target == null || !mounted) return;
    setState(() {
      _review = null;
      _error = null;
      _decisions[family.id] = RestoreDecision(
        familyId: family.id,
        action: RestoreAction.replace,
        targetFamilyId: target.id,
      );
    });
  }

  Future<void> _preview() async {
    setState(() {
      _busy = true;
      _error = null;
      _message = '正在核对依赖和替换影响…';
    });
    try {
      final review = await widget.service.review(
        widget.backup,
        _decisions.values.toList(growable: false),
        cancelled: () => _stopped,
      );
      if (!_stopped) {
        setState(() {
          _catalog = review.catalog;
          _review = review;
          _reviewPage = 0;
          _issuePage = 0;
          _replaceAcknowledged = false;
        });
      }
    } catch (error) {
      if (!_stopped) setState(() => _error = _failure(error));
    } finally {
      _finishOperation();
    }
  }

  Future<void> _prepare() async {
    final review = _review;
    if (review == null || !review.canPrepare || _busy) return;
    setState(() {
      _busy = true;
      _error = null;
      _message = '正在建立并验证合并书库，请保持应用开启…';
    });
    try {
      final preview = await widget.service.prepare(
        widget.backup,
        review,
        cancelled: () => _stopped,
      );
      if (_stopped) {
        preview.discardCredentials();
        await widget.service.discardPrepared(preview);
        return;
      }
      if (!mounted) return;
      Navigator.pop(context, SelectiveRestorePrepared(preview, review));
    } catch (error) {
      if (!_stopped) {
        setState(() {
          // A changed library requires another dependency review.
          _review = null;
          _error = '${_failure(error)} 请重新预览依赖。';
        });
      }
    } finally {
      _finishOperation();
    }
  }

  Widget _family(RestoreFamily family) {
    final decision = _decisions[family.id];
    final action = decision?.action ?? RestoreAction.skip;
    final targetId = decision?.targetFamilyId;
    final targets = _catalog!.local.where((item) => item.id == targetId);
    final target = targets.isEmpty ? null : targets.first;
    return Card(
      key: ValueKey('restore-family-${family.id}'),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '${family.title}（备份书籍 #${family.id}）',
              style: Theme.of(context).textTheme.titleSmall,
            ),
            Text(
              '${family.sourceVersions} 个原文版本${family.removed ? ' · 包含移除标记' : ''}',
            ),
            const SizedBox(height: 8),
            DropdownButtonFormField<RestoreAction>(
              key: ValueKey('restore-action-${family.id}'),
              initialValue: action,
              isExpanded: true,
              decoration: const InputDecoration(labelText: '如何恢复'),
              items: const [
                DropdownMenuItem(value: RestoreAction.skip, child: Text('跳过')),
                DropdownMenuItem(
                  value: RestoreAction.copy,
                  child: Text('另存副本'),
                ),
                DropdownMenuItem(
                  value: RestoreAction.replace,
                  child: Text('替换指定本机书籍'),
                ),
              ],
              onChanged: _busy ? null : (value) => _change(family, value!),
            ),
            if (action == RestoreAction.replace) ...[
              const SizedBox(height: 6),
              Text(
                target == null
                    ? '必须选择要替换的本机书籍。不会按书名自动匹配。'
                    : '替换：${target.title}（本机书籍 #${target.id}，${target.sourceVersions} 个版本）',
              ),
              TextButton(
                key: ValueKey('restore-target-${family.id}'),
                onPressed: _busy ? null : () => _target(family),
                child: const Text('选择替换目标'),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _selection() {
    final families = _catalog!.incoming;
    final start = _page * _pageSize;
    final end = (start + _pageSize).clamp(0, families.length);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Text(
          '所有书籍默认跳过。另存副本会使用新身份；替换只作用于明确选定的本机书籍，需通过依赖检查。每次恢复包含该书全部原文版本。',
        ),
        const SizedBox(height: 8),
        Text('备份共 ${families.length} 本书，已选择 ${_decisions.length} 本。'),
        if (families.isEmpty) const Text('备份没有可选择的书籍。'),
        for (final family in families.sublist(start, end)) _family(family),
        _pagination(
          context,
          page: _page,
          count: families.length,
          pageSize: _pageSize,
          enabled: !_busy,
          change: (page) => setState(() => _page = page),
        ),
      ],
    );
  }

  Widget _reviewContent() {
    final review = _review!;
    final copies = review.decisions
        .where((item) => item.action == RestoreAction.copy)
        .length;
    final replacements = review.decisions
        .where((item) => item.action == RestoreAction.replace)
        .length;
    final decisions = review.decisions.where(
      (item) => item.action != RestoreAction.skip,
    );
    final issueCount = review.blockers.length + review.warnings.length;
    final issueStart = _issuePage * _pageSize;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          '将恢复 ${review.selectedFamilies} 本书、${review.selectedBooks} 个原文版本。',
        ),
        Text(
          '另存副本 $copies 本；替换 $replacements 本（本机 ${review.replacedBooks} 个原文版本）。',
        ),
        for (final decision
            in decisions.skip(_reviewPage * _pageSize).take(_pageSize))
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: Text(_decisionDescription(decision)),
          ),
        _pagination(
          context,
          page: _reviewPage,
          count: decisions.length,
          pageSize: _pageSize,
          enabled: !_busy,
          change: (page) => setState(() => _reviewPage = page),
        ),
        const SizedBox(height: 12),
        if (review.blockers.isNotEmpty) ...[
          Text(
            '以下问题需要修改选择后重新预览：',
            style: TextStyle(color: Theme.of(context).colorScheme.error),
          ),
        ],
        for (
          var i = issueStart;
          i < (issueStart + _pageSize).clamp(0, issueCount);
          i++
        )
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: Text(
              i < review.blockers.length
                  ? review.blockers[i]
                  : review.warnings[i - review.blockers.length],
            ),
          ),
        _pagination(
          context,
          page: _issuePage,
          count: issueCount,
          pageSize: _pageSize,
          enabled: !_busy,
          change: (page) => setState(() => _issuePage = page),
        ),
        const SizedBox(height: 12),
        const Text('确认后会建立新的合并书库，原书库保留；下次启动才切换。备份内的 API 密钥不导入，也不会自动继续 AI 任务。'),
        if (replacements > 0) ...[
          const SizedBox(height: 12),
          CheckboxListTile(
            key: const ValueKey('restore-replace-acknowledged'),
            contentPadding: EdgeInsets.zero,
            value: _replaceAcknowledged,
            controlAffinity: ListTileControlAffinity.leading,
            title: const Text('我已核对替换目标；新书库中目标书籍的本机点子、草稿和历史将被备份内容取代。原书库保留。'),
            onChanged: _busy
                ? null
                : (value) =>
                      setState(() => _replaceAcknowledged = value == true),
          ),
        ],
      ],
    );
  }

  String _decisionDescription(RestoreDecision decision) {
    final incoming = _catalog!.incoming.where(
      (item) => item.id == decision.familyId,
    );
    final source = incoming.isEmpty
        ? '备份书籍 #${decision.familyId}'
        : '${incoming.first.title}（备份 #${decision.familyId}）';
    if (decision.action == RestoreAction.copy) return '$source → 另存副本';
    final local = _catalog!.local.where(
      (item) => item.id == decision.targetFamilyId,
    );
    final target = local.isEmpty
        ? '本机书籍 #${decision.targetFamilyId}'
        : '${local.first.title}（本机 #${decision.targetFamilyId}）';
    return '$source → 替换 $target';
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_busy,
    child: AlertDialog(
      title: Text(_review == null ? '选择性合并书库' : '核对选择与依赖'),
      content: SizedBox(
        width: 650,
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: MediaQuery.sizeOf(context).height * .65,
          ),
          child: SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                if (_busy) ...[
                  const LinearProgressIndicator(),
                  const SizedBox(height: 8),
                  Text(_message),
                  const SizedBox(height: 12),
                ],
                if (_error != null) ...[
                  Text(
                    _error!,
                    key: const ValueKey('selective-restore-error'),
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.error,
                    ),
                  ),
                  const SizedBox(height: 12),
                ],
                if (_catalog != null)
                  (_review == null ? _selection() : _reviewContent()),
              ],
            ),
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: _closeWhenStopped ? null : _cancel,
          child: const Text('取消合并'),
        ),
        if (_review != null)
          TextButton(
            onPressed: _busy ? null : () => setState(() => _review = null),
            child: const Text('修改选择'),
          ),
        if (_review == null)
          FilledButton(
            key: const ValueKey('selective-restore-review'),
            onPressed: _busy || _decisions.isEmpty ? null : _preview,
            child: const Text('预览依赖'),
          )
        else
          FilledButton(
            key: const ValueKey('selective-restore-prepare'),
            onPressed:
                _busy ||
                    !_review!.canPrepare ||
                    !_replaceAcknowledged &&
                        _review!.decisions.any(
                          (item) => item.action == RestoreAction.replace,
                        )
                ? null
                : _prepare,
            child: const Text('确认合并并准备切换'),
          ),
      ],
    ),
  );
}

Widget _pagination(
  BuildContext context, {
  required int page,
  required int count,
  required int pageSize,
  required bool enabled,
  required ValueChanged<int> change,
}) {
  if (count <= pageSize) return const SizedBox.shrink();
  final pages = (count / pageSize).ceil();
  return Wrap(
    crossAxisAlignment: WrapCrossAlignment.center,
    spacing: 8,
    children: [
      TextButton(
        onPressed: enabled && page > 0 ? () => change(page - 1) : null,
        child: const Text('上一页'),
      ),
      Text('第 ${page + 1} / $pages 页'),
      TextButton(
        onPressed: enabled && page + 1 < pages ? () => change(page + 1) : null,
        child: const Text('下一页'),
      ),
    ],
  );
}

class _RestoreTargetDialog extends StatefulWidget {
  const _RestoreTargetDialog({required this.families, this.selected});
  final List<RestoreFamily> families;
  final int? selected;

  @override
  State<_RestoreTargetDialog> createState() => _RestoreTargetDialogState();
}

class _RestoreTargetDialogState extends State<_RestoreTargetDialog> {
  var _page = 0;
  @override
  Widget build(BuildContext context) {
    final start = _page * 12;
    final end = (start + 12).clamp(0, widget.families.length);
    return AlertDialog(
      title: const Text('选择要替换的本机书籍'),
      content: SizedBox(
        width: 550,
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: MediaQuery.sizeOf(context).height * .6,
          ),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text('请选择明确要替换的本机书籍。相同书名不代表相同内容。'),
                if (widget.families.isEmpty)
                  const Text('本机没有可替换的书籍，可返回选择另存副本。'),
                for (final family in widget.families.sublist(start, end))
                  ListTile(
                    key: ValueKey('restore-local-family-${family.id}'),
                    title: Text('${family.title}（本机书籍 #${family.id}）'),
                    subtitle: Text('${family.sourceVersions} 个原文版本'),
                    selected: family.id == widget.selected,
                    onTap: () => Navigator.pop(context, family),
                  ),
                _pagination(
                  context,
                  page: _page,
                  count: widget.families.length,
                  pageSize: 12,
                  enabled: true,
                  change: (page) => setState(() => _page = page),
                ),
              ],
            ),
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('返回'),
        ),
      ],
    );
  }
}
