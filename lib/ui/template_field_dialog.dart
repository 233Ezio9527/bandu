import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../ai/template_preferences.dart';

Future<Set<TemplateField>?> showTemplateFieldSelection(
  BuildContext context,
  CompanionTemplateEntry entry, {
  Set<TemplateField>? initial,
  String title = '选择要覆盖的字段',
  String confirmLabel = '确认应用',
}) => showDialog<Set<TemplateField>>(
  context: context,
  builder: (_) => TemplateFieldDialog(
    entry: entry,
    initial: initial ?? entry.fields,
    title: title,
    confirmLabel: confirmLabel,
  ),
);

class TemplateFieldDialog extends StatefulWidget {
  const TemplateFieldDialog({
    super.key,
    required this.entry,
    required this.initial,
    required this.title,
    required this.confirmLabel,
  });
  final CompanionTemplateEntry entry;
  final Set<TemplateField> initial;
  final String title, confirmLabel;
  @override
  State<TemplateFieldDialog> createState() => _TemplateFieldDialogState();
}

class _TemplateFieldDialogState extends State<TemplateFieldDialog> {
  late Set<TemplateField> _selected = widget.initial.intersection(
    widget.entry.fields,
  );
  void select(Set<TemplateField> values) =>
      setState(() => _selected = values.intersection(widget.entry.fields));
  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(widget.title),
    content: SizedBox(
      width: 560,
      height: math.min(480, MediaQuery.sizeOf(context).height * .55),
      child: ListView(
        key: const ValueKey('template-fields-list'),
        children: [
          const Text('只覆盖勾选字段。接口、密钥、防剧透、已读权限、阅读位置、历史成果和运行许可沿用目标书；不会请求 AI。'),
          Wrap(
            spacing: 8,
            children: [
              TextButton(
                key: const ValueKey('template-fields-ai-only'),
                onPressed: widget.entry.fields.any((f) => !f.isReading)
                    ? () => select({
                        ...templateAiFields,
                        TemplateField.analysisMode,
                      })
                    : null,
                child: const Text('只选 AI'),
              ),
              TextButton(
                key: const ValueKey('template-fields-reading-only'),
                onPressed: widget.entry.fields.any((f) => f.isReading)
                    ? () => select(templateReadingFields)
                    : null,
                child: const Text('只选排版'),
              ),
              TextButton(
                key: const ValueKey('template-fields-all'),
                onPressed: () => select(widget.entry.fields),
                child: const Text('全选可复制字段'),
              ),
            ],
          ),
          for (final field in TemplateField.values.where(
            widget.entry.fields.contains,
          ))
            CheckboxListTile(
              key: ValueKey('template-field-${field.name}'),
              contentPadding: EdgeInsets.zero,
              value: _selected.contains(field),
              title: Text(field.label),
              subtitle: Text(
                widget.entry.describe(field),
                maxLines: 4,
                overflow: TextOverflow.ellipsis,
              ),
              onChanged: (value) => setState(() {
                if (value == true) {
                  _selected.add(field);
                } else {
                  _selected.remove(field);
                }
              }),
            ),
        ],
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('取消'),
      ),
      FilledButton(
        key: const ValueKey('template-fields-confirm'),
        onPressed: _selected.isEmpty
            ? null
            : () => Navigator.pop(context, Set<TemplateField>.of(_selected)),
        child: Text(widget.confirmLabel),
      ),
    ],
  );
}
