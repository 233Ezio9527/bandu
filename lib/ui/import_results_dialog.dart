import 'package:flutter/material.dart';

import '../data/book_import.dart';

Future<void> showImportResults(
  BuildContext context,
  List<BookImportResult> results, {
  required int total,
}) => showDialog<void>(
  context: context,
  builder: (_) => AlertDialog(
    title: const Text('导入结果'),
    content: SizedBox(
      width: 560,
      height: 320,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            '成功 ${results.where((r) => r.status == BookImportStatus.imported || r.status == BookImportStatus.existing).length} / $total 本',
          ),
          if (results.length < total)
            Text('还有 ${total - results.length} 本未处理；继续时请重新选择这些文件。'),
          const Text('文字书籍默认随阅读解析。打开新书后可选择解析方式；不会因导入自动请求 AI。'),
          const SizedBox(height: 8),
          Expanded(
            child: ListView.builder(
              itemCount: results.length,
              itemBuilder: (_, i) {
                final result = results[i];
                final status = switch (result.status) {
                  BookImportStatus.imported => '已导入',
                  BookImportStatus.existing => '使用已有书籍，保留进度和记录',
                  BookImportStatus.skipped => '已跳过',
                  BookImportStatus.paused => '已暂停',
                  BookImportStatus.failed => '未完成',
                };
                return ListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text(result.name),
                  subtitle: Text(
                    '$status${result.error.isEmpty ? '' : '\n${result.error}'}${result.notice.isEmpty ? '' : '\n${result.notice}'}',
                  ),
                );
              },
            ),
          ),
        ],
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('关闭'),
      ),
    ],
  ),
);
