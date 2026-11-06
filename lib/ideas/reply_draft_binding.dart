import 'dart:convert';

import 'discussion_draft.dart';
import 'summary_context.dart';
import 'reply_identity.dart';

/// Only the UI-owned reserved formats participate. The older summary marker
/// in a reply key keeps its existing restore mapping, but remains UI text.
class ReplyDraftBinding {
  ReplyDraftBinding._(this.ownerId, this.discussion, this.summary);
  final int ownerId;
  final DiscussionReplyDraft? discussion;
  final SummaryReplyDraft? summary;
  bool get isDiscussion => discussion != null;
  int? get parentId => discussion?.parentId ?? summary?.parentId;
  int? get editId => summary?.editId;
  static ReplyDraftBinding? parse(String name, String body) {
    final reply = RegExp(r'^reply:([1-9][0-9]*)$').firstMatch(name);
    if (reply != null) {
      final draft = DiscussionReplyDraft.decode(body);
      return !draft.hasSelection
          ? null
          : ReplyDraftBinding._(int.parse(reply[1]!), draft, null);
    }
    final book = RegExp(r'^summary:([1-9][0-9]*)$').firstMatch(name);
    if (book == null) return null;
    Object? raw;
    try {
      raw = jsonDecode(body);
    } on FormatException {
      return null;
    }
    if (raw is! Map || raw['format'] != 'bandu-summary-reply-v1') return null;
    return ReplyDraftBinding._(
      int.parse(book[1]!),
      null,
      SummaryReplyDraft.decode(body),
    );
  }

  String bind({
    required int? ownerBookId,
    required ReplyParentIdentity? parent,
    ReplyEditIdentity? edit,
  }) {
    final discussion = this.discussion;
    final identity = bindReplyDraftIdentity(
      discussion?.identity ?? summary!.identity,
      parentId: parentId,
      editId: editId,
      ownerBookId: ownerBookId,
      ownerIdeaId: discussion == null ? null : ownerId,
      kind: discussion == null ? 'summary' : 'discussion',
      parent: parent,
      edit: edit,
      allowUnstamped: discussion == null,
    );
    return discussion != null
        ? DiscussionReplyDraft(
            discussion.text,
            parentId: parentId,
            identity: identity,
          ).encode()
        : SummaryReplyDraft(
            summary!.text,
            parentId: parentId,
            editId: editId,
            identity: identity,
          ).encode();
  }
}
