import 'dart:convert';

import 'reply_identity.dart';

/// A discussion draft belongs to its displayed branch, including an explicit
/// fresh discussion (null parent). Legacy text has no saved branch selection.
class DiscussionReplyDraft {
  const DiscussionReplyDraft(
    this.text, {
    this.parentId,
    this.hasSelection = true,
    this.identity = const ReplyDraftIdentity(),
  });
  final String text;
  final int? parentId;
  final bool hasSelection;
  final ReplyDraftIdentity identity;
  bool get unavailable =>
      identity.unavailable ||
      (hasSelection && parentId != null && identity.parentCreated == null);
  DiscussionReplyDraft withText(String value) => DiscussionReplyDraft(
    value,
    parentId: parentId,
    hasSelection: hasSelection,
    identity: identity,
  );

  String encode() => !hasSelection
      ? text
      : jsonEncode({
          'format': 'bandu-idea-reply-v1',
          'text': text,
          'parent': parentId,
          ...identity.toJson(forceUnavailable: unavailable),
        });

  factory DiscussionReplyDraft.decode(String value) {
    dynamic decoded;
    try {
      decoded = jsonDecode(value);
    } on FormatException {
      return DiscussionReplyDraft(value, hasSelection: false);
    }
    if (decoded is! Map || decoded['format'] != 'bandu-idea-reply-v1') {
      return DiscussionReplyDraft(value, hasSelection: false);
    }
    final parent = decoded['parent'];
    if (decoded['text'] is! String ||
        (decoded['text'] as String).length > 64000 ||
        !decoded.containsKey('parent') ||
        (parent != null && (parent is! int || parent <= 0)) ||
        decoded.keys.any(
          (key) => ![
            'format',
            'text',
            'parent',
            'parentCreated',
            'unavailable',
          ].contains(key),
        )) {
      throw StateError('点子追问草稿格式无效');
    }
    return DiscussionReplyDraft(
      decoded['text'] as String,
      parentId: parent as int?,
      identity: ReplyDraftIdentity.decode(decoded, parentId: parent),
    );
  }
}
