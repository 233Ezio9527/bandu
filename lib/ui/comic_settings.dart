import 'package:flutter/material.dart';

import 'paper_page.dart';

import '../data/comic_options.dart';

Future<ComicReadingOptions?> showComicSettings(
  BuildContext context,
  ComicReadingOptions initial,
) => showDialog<ComicReadingOptions>(
  context: context,
  builder: (_) => _Settings(initial),
);

class _Settings extends StatefulWidget {
  const _Settings(this.initial);
  final ComicReadingOptions initial;
  @override
  State<_Settings> createState() => _SettingsState();
}

class _SettingsState extends State<_Settings> {
  late ComicReadingOptions _value = widget.initial;
  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('漫画阅读设置'),
    content: SizedBox(
      width: 420,
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const PaperSectionTitle('阅读方式'),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              children: [
                for (final item in {
                  'paged': '单页',
                  'scroll': '连续滚动',
                  'spread': '横屏双页',
                }.entries)
                  ChoiceChip(
                    label: Text(item.value),
                    selected: _value.mode == item.key,
                    onSelected: (_) => setState(
                      () => _value = _value.copyWith(mode: item.key),
                    ),
                  ),
              ],
            ),
            const SizedBox(height: 12),
            const PaperSectionTitle('页面缩放'),
            Wrap(
              spacing: 8,
              children: [
                for (final item in {'page': '整页', 'width': '适合宽度'}.entries)
                  ChoiceChip(
                    label: Text(item.value),
                    selected: _value.fit == item.key,
                    onSelected: (_) =>
                        setState(() => _value = _value.copyWith(fit: item.key)),
                  ),
              ],
            ),
            const PaperSectionTitle('翻页顺序'),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('反转图片顺序'),
              value: _value.reverse,
              onChanged: (v) =>
                  setState(() => _value = _value.copyWith(reverse: v)),
            ),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('从右向左阅读'),
              subtitle: const Text('双页位置和键盘左右方向随之调整'),
              value: _value.rtl,
              onChanged: (v) =>
                  setState(() => _value = _value.copyWith(rtl: v)),
            ),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('封面单独一页'),
              value: _value.coverSingle,
              onChanged: (v) =>
                  setState(() => _value = _value.copyWith(coverSingle: v)),
            ),
            const Text(
              '双页在宽屏横向窗口启用，窄屏自动显示单页。连续滚动按宽度显示图片。',
              style: TextStyle(fontSize: 12),
            ),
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
        onPressed: () => Navigator.pop(context, _value),
        child: const Text('保存'),
      ),
    ],
  );
}
