import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../data/reading_options.dart';
import 'models.dart';
import 'task_prompts.dart';

enum TemplateField {
  intents('伴读倾向'),
  prompt('共同提示词'),
  taskPrompts('各项任务补充提示词'),
  length('解释长度'),
  tone('语气'),
  extension('延伸程度'),
  ideaMode('灵感讨论倾向'),
  analysisMode('解析方式'),
  font('字体'),
  fontSize('字号'),
  lineHeight('行距'),
  paragraphGap('段间距'),
  margin('页边距'),
  firstLineIndent('首行缩进'),
  colors('主题与文字、背景颜色');

  const TemplateField(this.label);
  final String label;
  bool get isReading => index >= TemplateField.font.index;
}

const templateAiFields = {
  TemplateField.intents,
  TemplateField.prompt,
  TemplateField.taskPrompts,
  TemplateField.length,
  TemplateField.tone,
  TemplateField.extension,
  TemplateField.ideaMode,
};
const templateReadingFields = {
  TemplateField.font,
  TemplateField.fontSize,
  TemplateField.lineHeight,
  TemplateField.paragraphGap,
  TemplateField.margin,
  TemplateField.firstLineIndent,
  TemplateField.colors,
};

String? companionTemplateStamp(CompanionTemplateEntry? entry) => entry == null
    ? null
    : '${sha256.convert(utf8.encode(jsonEncode(entry.toJson())))}';

/// A snapshot of preferences, never source/read ranges, task runtime permission,
/// API assignment, credentials, quotas, spoiler access or generated history.
class CompanionTemplateEntry {
  CompanionTemplateEntry({
    required this.name,
    required this.ai,
    this.reading = const ReadingOptions(),
    this.fontSize = 20,
    this.analysisMode = 'asRead',
    Set<TemplateField> fields = templateAiFields,
    this.isDefault = false,
  }) : fields = Set.unmodifiable(fields);

  final String name;
  final CompanionSettings ai;
  final ReadingOptions reading;
  final double fontSize;
  final String analysisMode;
  final Set<TemplateField> fields;
  final bool isDefault;

  CompanionTemplateEntry copyWith({
    String? name,
    Set<TemplateField>? fields,
    bool? isDefault,
  }) => CompanionTemplateEntry(
    name: name ?? this.name,
    ai: ai,
    reading: reading,
    fontSize: fontSize,
    analysisMode: analysisMode,
    fields: fields ?? this.fields,
    isDefault: isDefault ?? this.isDefault,
  );

  void validate() {
    if (name.trim().isEmpty ||
        name.length > 40 ||
        name.contains(RegExp(r'[\x00-\x1f]')) ||
        fields.isEmpty ||
        !fontSize.isFinite ||
        fontSize < 14 ||
        fontSize > 32 ||
        !['none', 'asRead', 'full'].contains(analysisMode) ||
        ai.prompt.length > 4000 ||
        ai.tone.length > 500 ||
        ai.intents.length > 10 ||
        ai.intents.any((v) => v.isEmpty || v.length > 100) ||
        ai.length.length > 40 ||
        ai.extension.length > 40 ||
        !CompanionSettings.ideaModes.contains(ai.ideaMode)) {
      throw const FormatException('模板名称或偏好超出支持范围');
    }
    reading.validate();
    validateTaskPrompts(ai.taskPrompts);
  }

  CompanionSettings applyAi(
    CompanionSettings target,
    Set<TemplateField> selected,
  ) {
    _checkFields(selected);
    final result = target.toJson(), source = ai.toJson();
    for (final field in selected.where(templateAiFields.contains)) {
      result[field.name] = source[field.name];
    }
    return CompanionSettings.decode(jsonEncode(result));
  }

  ReadingOptions applyReading(
    ReadingOptions target,
    Set<TemplateField> selected,
  ) {
    _checkFields(selected);
    final result = target.toJson(), source = reading.toJson();
    for (final field in selected.where((field) => field.isReading)) {
      if (field == TemplateField.fontSize) continue;
      if (field == TemplateField.colors) {
        result['foreground'] = source['foreground']!;
        result['background'] = source['background']!;
      } else {
        result[field.name] = source[field.name]!;
      }
    }
    // hideUnreadTitles is deliberately inherited from the destination.
    return ReadingOptions.decode(jsonEncode(result));
  }

  void _checkFields(Set<TemplateField> selected) {
    if (selected.isEmpty || !fields.containsAll(selected)) {
      throw const FormatException('请选择模板中已有的覆盖字段');
    }
  }

  Map<String, Object?> toJson() {
    validate();
    final safeAi = applyAi(const CompanionSettings(), fields);
    final safeReading = applyReading(const ReadingOptions(), fields).toJson()
      ..remove('hideUnreadTitles');
    return {
      ...safeAi.toJson(),
      '_template': {
        'version': 1,
        'fields': [
          for (final field in TemplateField.values)
            if (fields.contains(field)) field.name,
        ],
        'reading': safeReading,
        'fontSize': fields.contains(TemplateField.fontSize) ? fontSize : 20,
        'analysisMode': fields.contains(TemplateField.analysisMode)
            ? analysisMode
            : 'asRead',
        'isDefault': isDefault,
      },
    };
  }

  factory CompanionTemplateEntry.decode(String name, String raw) {
    if (raw.length > 65536) throw const FormatException('模板过长');
    final value = jsonDecode(raw) as Map<String, dynamic>;
    final ai = CompanionSettings.decode(raw);
    final meta = value['_template'];
    if (meta == null) {
      final legacy = CompanionTemplateEntry(name: name, ai: ai);
      legacy.validate();
      return legacy;
    }
    if (meta is! Map ||
        meta['version'] != 1 ||
        meta.keys.any(
          (k) => !const {
            'version',
            'fields',
            'reading',
            'fontSize',
            'analysisMode',
            'isDefault',
          }.contains(k),
        ) ||
        meta['fields'] is! List ||
        meta['isDefault'] is! bool ||
        meta['reading'] is! Map ||
        meta['fontSize'] is! num ||
        meta['analysisMode'] is! String) {
      throw const FormatException('模板结构无效');
    }
    final rawFields = meta['fields'] as List;
    if (rawFields.length > TemplateField.values.length ||
        rawFields.toSet().length != rawFields.length ||
        rawFields.any(
          (name) => !TemplateField.values.any((f) => f.name == name),
        )) {
      throw const FormatException('模板覆盖字段无效');
    }
    final reading = meta['reading'] as Map;
    if (reading.keys.any(
      (key) => !const {
        'font',
        'lineHeight',
        'paragraphGap',
        'margin',
        'firstLineIndent',
        'foreground',
        'background',
      }.contains(key),
    )) {
      throw const FormatException('模板包含不可复制的阅读设置');
    }
    final result = CompanionTemplateEntry(
      name: name,
      ai: ai,
      reading: ReadingOptions.decode(jsonEncode(reading)),
      fontSize: (meta['fontSize'] as num).toDouble(),
      analysisMode: meta['analysisMode'] as String,
      fields: {
        for (final key in rawFields)
          TemplateField.values.firstWhere((f) => f.name == key),
      },
      isDefault: meta['isDefault'] as bool,
    );
    result.validate();
    return result;
  }

  String describe(TemplateField field) => switch (field) {
    TemplateField.intents => ai.intents.join('、'),
    TemplateField.prompt => ai.prompt.isEmpty ? '清空共同提示词' : ai.prompt,
    TemplateField.taskPrompts =>
      ai.taskPrompts.isEmpty
          ? '清空任务补充提示词'
          : ai.taskPrompts.entries
                .map((e) => '${e.key.label}：${e.value}')
                .join('\n'),
    TemplateField.length => ai.length,
    TemplateField.tone => ai.tone,
    TemplateField.extension => ai.extension,
    TemplateField.ideaMode => ai.ideaMode,
    TemplateField.analysisMode => switch (analysisMode) {
      'none' => '暂不解析',
      'full' => '全文解析（仍需单独确认）',
      _ => '随阅读解析',
    },
    TemplateField.font => reading.font,
    TemplateField.fontSize => '${fontSize.round()}',
    TemplateField.lineHeight => '${reading.lineHeight}',
    TemplateField.paragraphGap => '${reading.paragraphGap}',
    TemplateField.margin => '${reading.margin}',
    TemplateField.firstLineIndent =>
      reading.firstLineIndent < 0 ? '沿用出版排版' : '${reading.firstLineIndent} 字',
    TemplateField.colors =>
      reading.background == null
          ? '沿用出版颜色'
          : '文字 #${reading.foreground!.toRadixString(16)} / 背景 #${reading.background!.toRadixString(16)}',
  };
}
