import 'package:flutter/material.dart';

import 'paper_page.dart';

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
                const PaperSectionTitle('阅读方式'),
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
                const PaperSectionTitle('页面缩放'),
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
                const Text('设置只用于这本 PDF。'),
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
