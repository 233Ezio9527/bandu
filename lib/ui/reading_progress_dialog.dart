import 'package:flutter/material.dart';

import 'stable_slider.dart';

Future<int?> showReadingProgressDialog(
  BuildContext context, {
  required int position,
  required int units,
}) => showDialog<int>(
  context: context,
  builder: (_) => _ProgressDialog(position: position, units: units),
);

class _ProgressDialog extends StatefulWidget {
  const _ProgressDialog({required this.position, required this.units});
  final int position, units;
  @override
  State<_ProgressDialog> createState() => _ProgressDialogState();
}

class _ProgressDialogState extends State<_ProgressDialog> {
  late double _percent = widget.units <= 1
      ? 0
      : (widget.position / (widget.units - 1) * 100).clamp(0, 100);
  late final _input = TextEditingController(text: _percent.toStringAsFixed(2));
  String? _error;
  @override
  void dispose() {
    _input.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('跳转阅读进度'),
    content: SizedBox(
      width: 420,
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Text('按原文位置定位，跳过的内容不会标记为已读。'),
            StableSlider(
              child: Slider(
                value: _percent,
                min: 0,
                max: 100,
                divisions: 1000,
                label: '${_percent.toStringAsFixed(1)}%',
                onChanged: (value) => setState(() {
                  _percent = value;
                  _input.text = value.toStringAsFixed(1);
                  _error = null;
                }),
              ),
            ),
            TextField(
              controller: _input,
              key: const ValueKey('progress-percent'),
              keyboardType: const TextInputType.numberWithOptions(
                decimal: true,
              ),
              maxLength: 8,
              decoration: InputDecoration(
                labelText: '位置百分比（0–100）',
                suffixText: '%',
                errorText: _error,
              ),
              onChanged: (text) {
                final value = double.tryParse(text);
                if (value != null &&
                    value.isFinite &&
                    value >= 0 &&
                    value <= 100) {
                  setState(() => _percent = value);
                }
              },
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
        onPressed: () {
          final value = double.tryParse(_input.text);
          if (value == null || !value.isFinite || value < 0 || value > 100) {
            setState(() => _error = '请输入 0–100 之间的数字');
            return;
          }
          final offset = widget.units <= 1
              ? 0
              : ((widget.units - 1) * value / 100).round();
          Navigator.pop(context, offset);
        },
        child: const Text('跳转'),
      ),
    ],
  );
}
