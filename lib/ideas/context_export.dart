import 'attachment.dart';

Iterable<({String heading, String body})> ideaContextExport(
  Object? raw, {
  required int bookId,
  int? explanationId,
  String excerpt = '',
}) sync* {
  final items = IdeaAttachment.decode(
    raw,
    ownerBookId: bookId,
    hasLegacy: explanationId != null,
    legacyUnits: excerpt.length,
  );
  for (var index = 0; index < items.length; index++) {
    final item = items[index];
    yield (
      heading:
          '上下文 ${index + 1} · ${item.kind == 'original' ? '原文片段' : 'AI 解读片段（可能有误）'}',
      body:
          '出处：书籍 #${item.bookId}；UTF-16 [${item.start}, ${item.end})'
          '${item.explanationId == null ? '' : '；解释 #${item.explanationId}'}。\n'
          '来源 SHA-256：${item.sourceHash}\n过滤版本：${item.filterVersion}\n\n${item.text}',
    );
  }
}
