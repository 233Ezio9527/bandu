const reportDirections = ['情节、人物与关系', '世界观、设定与动物种族', '结构节奏、隐喻与伏笔', '语言、文风与典故'];

/// Human-readable user preference retained in the existing report snapshot.
/// Stable preset order avoids treating chip tap order as a different request.
String composeReportDirections(Set<String> selected, String custom) {
  if (selected.any((value) => !reportDirections.contains(value))) {
    throw const FormatException('报告关注方向无效');
  }
  final extra = custom.trim();
  final result = [
    for (final direction in reportDirections)
      if (selected.contains(direction)) direction,
    if (extra.isNotEmpty) extra,
  ].join('；');
  if (result.isEmpty) {
    throw const FormatException('请选择关注方向，或填写补充说明');
  }
  if (result.length > 4000) {
    throw const FormatException('关注方向与补充说明合计不能超过 4000 字符');
  }
  return result;
}
