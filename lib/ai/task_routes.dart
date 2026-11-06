enum AiTask {
  explanation('伴读解释'),
  followUp('伴读追问'),
  ideaDiscussion('灵感讨论'),
  ideaSummary('灵感总结'),
  chapterRule('章节规则辅助'),
  apiProbe('接口连接测试'),
  analysis('小说资料解析'),
  deepReport('深度拆书报告'),
  wholeBookChat('整书聊天');

  const AiTask(this.label);
  final String label;
}

/// Empty fields inherit the book's main API and that API's model. A model
/// override reuses the selected API's address, credential and request limits.
class AiTaskRoute {
  const AiTaskRoute({this.profileId, this.model = ''});
  final String? profileId;
  final String model;
  bool get inherited => profileId == null && model.trim().isEmpty;

  void validate() {
    if (profileId != null &&
        !RegExp(r'^[a-zA-Z0-9_-]{1,200}$').hasMatch(profileId!)) {
      throw const FormatException('任务接口标识无效');
    }
    if (model.length > 200 || RegExp(r'[\x00-\x1f\x7f]').hasMatch(model)) {
      throw const FormatException('模型标识最多 200 字符，不包含换行或控制字符');
    }
  }

  Map<String, Object?> toJson() => {
    'profileId': profileId,
    'model': model.trim(),
  };
  factory AiTaskRoute.fromJson(Map<dynamic, dynamic> json) {
    final route = AiTaskRoute(
      profileId: json['profileId'] as String?,
      model: json['model'] as String? ?? '',
    );
    route.validate();
    return route;
  }

  @override
  bool operator ==(Object other) =>
      other is AiTaskRoute &&
      other.profileId == profileId &&
      other.model == model;
  @override
  int get hashCode => Object.hash(profileId, model);
}

Map<AiTask, AiTaskRoute> decodeTaskRoutes(dynamic json) {
  if (json == null) return const {};
  if (json is! Map || json.length > AiTask.values.length) {
    throw const FormatException('任务模型设置无效');
  }
  final result = <AiTask, AiTaskRoute>{};
  for (final entry in json.entries) {
    final task = AiTask.values.where((t) => t.name == entry.key).firstOrNull;
    if (task == null || entry.value is! Map) {
      throw const FormatException('无法识别的任务模型设置');
    }
    final route = AiTaskRoute.fromJson(entry.value as Map);
    if (!route.inherited) result[task] = route;
  }
  return Map.unmodifiable(result);
}
