import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../core/text_encoding.dart';

Future<TextEncoding?> showTextEncodingDialog(
  BuildContext context,
  File file,
  String name,
) => showDialog<TextEncoding>(
  context: context,
  barrierDismissible: false,
  builder: (_) => TextEncodingDialog(file: file, name: name),
);

class TextEncodingDialog extends StatefulWidget {
  const TextEncodingDialog({super.key, required this.file, required this.name});
  final File file;
  final String name;
  @override
  State<TextEncodingDialog> createState() => _TextEncodingDialogState();
}

class _TextEncodingDialogState extends State<TextEncodingDialog> {
  TextEncoding? _selected;
  TextEncodingPreview? _preview;
  String? _error;
  int _epoch = 0;
  bool _busy = true;
  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final epoch = ++_epoch;
    setState(() {
      _busy = true;
      _preview = null;
      _error = null;
    });
    try {
      final value = await previewTextEncoding(widget.file, encoding: _selected);
      if (mounted && epoch == _epoch) setState(() => _preview = value);
    } catch (error) {
      if (mounted && epoch == _epoch) {
        setState(() => _error = '无法按此编码读取预览：$error');
      }
    } finally {
      if (mounted && epoch == _epoch) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    scrollable: true,
    title: Text(widget.name, maxLines: 2, overflow: TextOverflow.ellipsis),
    content: SizedBox(
      width: 560,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const Text('确认文字显示正常后再导入。原始文件保留，编码选择仅用于本次新导入。'),
          const SizedBox(height: 12),
          InputDecorator(
            decoration: const InputDecoration(
              labelText: '文本编码',
              border: OutlineInputBorder(),
            ),
            child: DropdownButtonHideUnderline(
              child: DropdownButton<TextEncoding?>(
                key: const ValueKey('import-encoding'),
                value: _selected,
                isExpanded: true,
                items: [
                  const DropdownMenuItem(value: null, child: Text('自动识别')),
                  for (final e in TextEncoding.values)
                    DropdownMenuItem(value: e, child: Text(e.label)),
                ],
                onChanged: (value) {
                  setState(() => _selected = value);
                  _load();
                },
              ),
            ),
          ),
          const SizedBox(height: 12),
          if (_busy) const LinearProgressIndicator(),
          if (_error != null)
            Text(
              _error!,
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
          if (_preview case final value?) ...[
            Text('${value.encoding.label} · ${value.bytes} 字节'),
            Text(value.reason),
            const SizedBox(height: 8),
            Container(
              height: math.min(240, MediaQuery.sizeOf(context).height * .3),
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                border: Border.all(
                  color: Theme.of(context).colorScheme.outlineVariant,
                ),
              ),
              child: SingleChildScrollView(
                child: SelectableText(
                  value.text.isEmpty ? '（空文本）' : value.text,
                  key: const ValueKey('encoding-preview'),
                  style: const TextStyle(height: 1.6),
                ),
              ),
            ),
            const SizedBox(height: 6),
            const Text('预览最多读取开头 64 KiB、显示 4096 个原文单元；导入仍逐块校验全部文本。'),
          ],
        ],
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('跳过此文件'),
      ),
      FilledButton(
        onPressed: _busy || _preview == null
            ? null
            : () => Navigator.pop(context, _preview!.encoding),
        child: const Text('使用此编码导入'),
      ),
    ],
  );
}
