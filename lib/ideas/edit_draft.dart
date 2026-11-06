import 'dart:convert';

import 'revision_context.dart';

/// Unsaved personal editing state. No canonical note or AI run changes until
/// the reader explicitly commits it; database ownership comes from `edit:<id>`.
class IdeaEditDraft {
  const IdeaEditDraft({
    required this.baseCreated,
    required this.baseUpdated,
    required this.title,
    required this.body,
    required this.rawTags,
    required this.context,
  });

  static const format = 'bandu-idea-edit-v1';
  final String baseCreated, baseUpdated, title, body, rawTags;
  final IdeaRevisionContext context;

  Map<String, Object?> toJson() => {
    'format': format,
    'baseCreated': baseCreated,
    'baseUpdated': baseUpdated,
    'title': title,
    'body': body,
    'rawTags': rawTags,
    'context': {
      'explanation': context.legacy.explanationId,
      'excerpt': context.legacy.excerpt,
      'attachments': context.attachments.map((item) => item.toJson()).toList(),
    },
  };

  String encode() => jsonEncode(toJson());

  static IdeaEditDraft? decode(String encoded, {required int bookId}) {
    if (encoded.isEmpty) return null;
    if (bookId <= 0 ||
        encoded.length > 600000 ||
        utf8.encode(encoded).length > 600000) {
      throw StateError('点子编辑草稿超过上限或所属书籍无效');
    }
    final raw = jsonDecode(encoded);
    const fields = {
      'format',
      'baseCreated',
      'baseUpdated',
      'title',
      'body',
      'rawTags',
      'context',
    };
    if (raw is! Map<String, dynamic> ||
        raw.length != fields.length ||
        raw.keys.any((key) => !fields.contains(key)) ||
        raw['format'] != format ||
        raw['context'] is! Map) {
      throw StateError('点子编辑草稿格式无效，原草稿已保留');
    }
    String text(String key, int limit) {
      final value = raw[key];
      if (value is! String || value.length > limit) {
        throw StateError('点子编辑草稿字段无效：$key');
      }
      return value;
    }

    final context = raw['context'] as Map;
    const contextFields = {'explanation', 'excerpt', 'attachments'};
    if (context.length != contextFields.length ||
        context.keys.any((key) => !contextFields.contains(key))) {
      throw StateError('点子编辑草稿上下文格式无效');
    }
    final parsed = IdeaRevisionContext.decode(context, bookId: bookId);
    if (parsed == null) throw StateError('点子编辑草稿缺少明确上下文');
    return IdeaEditDraft(
      baseCreated: text('baseCreated', 100),
      baseUpdated: text('baseUpdated', 100),
      // Drafts preserve unfinished/temporarily invalid editor input. Visible
      // character counters differ from canonical UTF16 limits for astral and
      // combining text; explicit commit still uses repository validation.
      title: text('title', 1000),
      body: text('body', 64000),
      rawTags: text('rawTags', 4000),
      context: parsed,
    );
  }
}
