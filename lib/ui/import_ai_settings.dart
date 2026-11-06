import 'package:flutter/material.dart';

import '../ai/models.dart';
import '../data/import_review.dart';

class ImportAiSettingsEditor extends StatelessWidget {
  const ImportAiSettingsEditor({
    super.key,
    required this.settings,
    required this.profiles,
    required this.onChanged,
    this.enabled = true,
  });
  final ImportReviewSettings settings;
  final List<ApiProfile> profiles;
  final ValueChanged<ImportReviewSettings> onChanged;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    if (settings.contentType == 'comic') {
      return const Text('漫画仅阅读，不发送原文或图片给 AI。');
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        DropdownButtonFormField<String>(
          key: const ValueKey('import-api-profile'),
          initialValue: settings.profileId ?? '',
          isExpanded: true,
          decoration: const InputDecoration(
            labelText: '本书 API',
            border: OutlineInputBorder(),
          ),
          items: [
            const DropdownMenuItem(value: '', child: Text('使用 API 池默认配置')),
            for (final profile in profiles)
              DropdownMenuItem(
                value: profile.id,
                child: Text(
                  profile.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            if (settings.profileId != null &&
                !profiles.any((p) => p.id == settings.profileId))
              DropdownMenuItem(
                value: settings.profileId,
                child: const Text('原选择已移除，请重新选择'),
              ),
          ],
          onChanged: !enabled
              ? null
              : (value) => onChanged(
                  settings.copyWith(
                    profileId: value,
                    useDefaultProfile: value == null || value.isEmpty,
                    overrideAi: true,
                  ),
                ),
        ),
        const SizedBox(height: 10),
        if (settings.contentType != 'report')
          DropdownButtonFormField<String>(
            key: const ValueKey('import-analysis-mode'),
            initialValue: settings.analysisMode,
            isExpanded: true,
            decoration: const InputDecoration(
              labelText: '小说解析方式',
              border: OutlineInputBorder(),
            ),
            items: const [
              DropdownMenuItem(value: 'none', child: Text('暂不做 AI 解析')),
              DropdownMenuItem(value: 'asRead', child: Text('随阅读解析（默认）')),
              DropdownMenuItem(value: 'full', child: Text('全文预解析：导入后先查看估算')),
            ],
            onChanged: !enabled
                ? null
                : (value) => onChanged(
                    settings.copyWith(analysisMode: value, overrideAi: true),
                  ),
          ),
        const SizedBox(height: 6),
        const Text('这里只保存选择，不会请求 AI。全文预解析须先查看 token 估算，再单独确认开始；扫描 PDF 不做 OCR。'),
        if (profiles.isEmpty) const Text('API 池尚未配置；可以先导入阅读，稍后设置 API。'),
        CheckboxListTile(
          key: const ValueKey('import-override-ai'),
          contentPadding: EdgeInsets.zero,
          title: const Text('更新已有原文时，也应用以上 API 和解析方式'),
          subtitle: const Text('未勾选时沿用原书配置；新书按以上选择保存。'),
          value: settings.overrideAi,
          onChanged: !enabled
              ? null
              : (value) => onChanged(settings.copyWith(overrideAi: value)),
        ),
      ],
    );
  }
}
