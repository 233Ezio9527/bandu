import 'package:flutter/material.dart';

import '../data/pdf_options.dart';

Future<PdfReadingOptions?> showPdfSettings(
  BuildContext context,
  PdfReadingOptions initial,
) => showDialog<PdfReadingOptions>(
  context: context,
  builder: (context) {
    var value = initial;
    return StatefulBuilder(
      builder: (context, update) => AlertDialog(
        title: const Text('PDF 阅读设置'),
        content: SizedBox(
          width: 360,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text('阅读方式'),
                Wrap(
                  spacing: 8,
                  children: [
                    for (final entry in const {
                      'scroll': '连续滚动',
                      'paged': '单页翻页',
                    }.entries)
                      ChoiceChip(
                        label: Text(entry.value),
                        selected: value.mode == entry.key,
                        onSelected: (_) => update(
                          () => value = value.copyWith(mode: entry.key),
                        ),
                      ),
                  ],
                ),
                const SizedBox(height: 16),
                const Text('页面适应'),
                Wrap(
                  spacing: 8,
                  children: [
                    for (final entry in const {
                      'width': '适应宽度',
                      'page': '整页显示',
                    }.entries)
                      ChoiceChip(
                        label: Text(entry.value),
                        selected: value.fit == entry.key,
                        onSelected: (_) => update(
                          () => value = value.copyWith(fit: entry.key),
                        ),
                      ),
                  ],
                ),
                const SizedBox(height: 12),
                const Text('为本书保存。PDF 保留原排版，仍可缩放、选文和跳转原书页码。'),
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, value),
            child: const Text('保存'),
          ),
        ],
      ),
    );
  },
);
