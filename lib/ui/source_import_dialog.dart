import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../data/book_import.dart';
import '../data/source_versions.dart';

Future<SourceImportDecision?> showSourceImportDialog(
  BuildContext context,
  List<SourceVersionCandidate> candidates,
) {
  if (candidates.isEmpty || candidates.length > 20) {
    throw ArgumentError('同名原书候选数量无效');
  }
  return showDialog<SourceImportDecision>(
    context: context,
    builder: (_) => _SourceImportDialog(candidates),
  );
}

class _SourceImportDialog extends StatefulWidget {
  const _SourceImportDialog(this.candidates);
  final List<SourceVersionCandidate> candidates;
  @override
  State<_SourceImportDialog> createState() => _SourceImportDialogState();
}

class _SourceImportDialogState extends State<_SourceImportDialog> {
  int? selected;
  @override
  Widget build(BuildContext context) => AlertDialog(
    scrollable: true,
    title: const Text('同名文件内容不同'),
    content: SizedBox(
      width: 520,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text(
            '可以作为独立新书导入，也可以为所选原书创建新原文版本。更新会保留完整旧原文、划线、解释与灵感；新版不会自动继承已读范围或开始重新解析。',
          ),
          const SizedBox(height: 12),
          SizedBox(
            height: math.min(280, MediaQuery.sizeOf(context).height * .32),
            child: ListView.builder(
              itemCount: widget.candidates.length + 1,
              itemBuilder: (_, index) {
                if (index == 0) {
                  return ListTile(
                    key: const ValueKey('source-import-separate'),
                    selected: selected == null,
                    leading: Icon(
                      selected == null
                          ? Icons.check_circle
                          : Icons.add_circle_outline,
                    ),
                    title: const Text('作为独立新书'),
                    subtitle: const Text('原书与阅读记录保持原样'),
                    onTap: () => setState(() {
                      selected = null;
                    }),
                  );
                }
                final candidate = widget.candidates[index - 1];
                final name = candidate.fingerprint?.name ?? '';
                return ListTile(
                  key: ValueKey('source-import-update-${candidate.book.id}'),
                  selected: selected == candidate.book.id,
                  enabled: candidate.verifiable,
                  leading: Icon(
                    selected == candidate.book.id
                        ? Icons.check_circle
                        : Icons.update,
                  ),
                  title: Text(
                    candidate.book.title,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                  subtitle: Text(
                    candidate.verifiable
                        ? '原文件：${name.isEmpty ? '未记录原名' : name} · 第 ${candidate.version.revision} 版'
                        : '旧原书尚未核验，暂不能更新',
                  ),
                  onTap: candidate.verifiable
                      ? () => setState(() {
                          selected = candidate.book.id;
                        })
                      : null,
                );
              },
            ),
          ),
          if (widget.candidates.any((c) => !c.verifiable))
            const Padding(
              padding: EdgeInsets.only(top: 8),
              child: Text('未核验的旧书可先在“存储与备份”中核验；本次也可以作为独立新书导入。'),
            ),
          if (widget.candidates.length == 20)
            const Padding(
              padding: EdgeInsets.only(top: 8),
              child: Text('这里只显示最近 20 本候选，也可从原书的版本入口指定更新。'),
            ),
        ],
      ),
    ),
    actions: [
      TextButton(
        key: const ValueKey('source-import-cancel'),
        onPressed: () => Navigator.pop(context),
        child: const Text('取消'),
      ),
      FilledButton(
        key: const ValueKey('source-import-confirm'),
        onPressed: () => Navigator.pop(
          context,
          selected == null
              ? const SourceImportDecision.separate()
              : SourceImportDecision.update(selected!),
        ),
        child: Text(selected == null ? '作为独立新书导入' : '创建新原文版本'),
      ),
    ],
  );
}
