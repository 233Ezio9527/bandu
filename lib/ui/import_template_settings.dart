import 'package:flutter/material.dart';

import '../ai/template_preferences.dart';
import '../data/import_review.dart';

CompanionTemplateEntry? importTemplateSelection(
  ImportReviewSettings settings,
  List<CompanionTemplateEntry> templates,
) {
  if (settings.templateName == '' ||
      settings.templateName == null && settings.inheritedContentType != null) {
    return null;
  }
  return templates
      .where(
        (entry) => settings.templateName == null
            ? entry.isDefault
            : entry.name == settings.templateName,
      )
      .firstOrNull;
}

ImportReviewSettings stampImportTemplateSettings(
  ImportReviewSettings settings,
  List<CompanionTemplateEntry> templates,
) {
  final stamp = companionTemplateStamp(
    importTemplateSelection(settings, templates),
  );
  return settings.copyWith(
    templateStamp: stamp,
    clearTemplateStamp: stamp == null,
  );
}

class ImportTemplateSettingsEditor extends StatelessWidget {
  const ImportTemplateSettingsEditor({
    super.key,
    required this.settings,
    required this.templates,
    required this.onChanged,
    this.enabled = true,
  });
  final ImportReviewSettings settings;
  final List<CompanionTemplateEntry> templates;
  final ValueChanged<ImportReviewSettings> onChanged;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    final selected = importTemplateSelection(settings, templates);
    final fields =
        settings.templateFields ?? selected?.fields ?? const <TemplateField>{};
    final defaultName = templates
        .where((entry) => entry.isDefault)
        .firstOrNull
        ?.name;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        DropdownButtonFormField<String>(
          key: const ValueKey('import-template-choice'),
          initialValue: settings.templateName ?? '\u0000',
          isExpanded: true,
          decoration: const InputDecoration(
            labelText: '本书模板',
            border: OutlineInputBorder(),
          ),
          items: [
            DropdownMenuItem(
              value: '\u0000',
              child: Text(
                settings.inheritedContentType != null
                    ? '自动：沿用原书设置'
                    : '新书默认${defaultName == null ? '（未设置）' : '：$defaultName'}',
              ),
            ),
            const DropdownMenuItem(value: '', child: Text('不套用模板')),
            for (final entry in templates)
              DropdownMenuItem(
                value: entry.name,
                child: Text(
                  entry.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            if (settings.templateName?.isNotEmpty == true &&
                !templates.any((e) => e.name == settings.templateName))
              DropdownMenuItem(
                value: settings.templateName,
                child: const Text('原选择已移除，请重新选择'),
              ),
          ],
          onChanged: !enabled
              ? null
              : (value) => onChanged(
                  settings.copyWith(
                    templateName: value == '\u0000' ? null : value,
                    useDefaultTemplate: value == '\u0000',
                    resetTemplateFields: true,
                    clearTemplateStamp: true,
                  ),
                ),
        ),
        const SizedBox(height: 6),
        const Text(
          '模板是独立副本；只覆盖勾选的偏好。API、密钥、防剧透权限、阅读进度和历史成果保持本书设置，不会启动 AI。更新原文默认沿用原书设置。',
        ),
        if (selected != null)
          ExpansionTile(
            key: ValueKey('import-template-fields-${selected.name}'),
            title: Text('预览并选择模板覆盖字段（${fields.length} 项）'),
            children: [
              for (final field in TemplateField.values.where(
                selected.fields.contains,
              ))
                CheckboxListTile(
                  key: ValueKey('import-template-field-${field.name}'),
                  contentPadding: EdgeInsets.zero,
                  title: Text(field.label),
                  subtitle: Text(
                    selected.describe(field),
                    maxLines: 4,
                    overflow: TextOverflow.ellipsis,
                  ),
                  value: fields.contains(field),
                  onChanged: !enabled
                      ? null
                      : (checked) {
                          final next = Set<TemplateField>.of(fields);
                          checked == true
                              ? next.add(field)
                              : next.remove(field);
                          onChanged(settings.copyWith(templateFields: next));
                        },
                ),
            ],
          ),
      ],
    );
  }
}
