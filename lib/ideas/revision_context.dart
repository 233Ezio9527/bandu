import 'dart:convert';

import 'attachment.dart';

/// Null means a pre-schema-29 text-only revision, so its absent context must
/// not silently erase the note's current attachments when loaded for editing.
class IdeaRevisionContext {
  const IdeaRevisionContext(this.legacy, this.attachments);
  final IdeaLegacyContext legacy;
  final List<IdeaAttachment> attachments;

  static IdeaRevisionContext? decode(Object? raw, {required int bookId}) {
    if (raw == null) return null;
    if (raw is String) {
      if (raw.length > 120000) throw StateError('旧版本上下文过大');
      raw = jsonDecode(raw);
    }
    if (raw is! Map) throw StateError('旧版本上下文格式无效');
    if (raw.isEmpty) return null;
    if (raw['excerpt'] is! String ||
        (raw['excerpt'] as String).length > 8000 ||
        raw['explanation'] != null &&
            (raw['explanation'] is! int || (raw['explanation'] as int) <= 0) ||
        raw['explanation'] == null && (raw['excerpt'] as String).isNotEmpty ||
        raw['attachments'] is! List) {
      throw StateError('旧版本上下文出处无效');
    }
    final legacy = (
      explanationId: raw['explanation'] as int?,
      excerpt: raw['excerpt'] as String,
    );
    final attachments = IdeaAttachment.decode(
      raw['attachments'],
      ownerBookId: bookId,
      hasLegacy: legacy.explanationId != null,
      legacyUnits: legacy.excerpt.length,
    );
    return IdeaRevisionContext(legacy, attachments);
  }
}
