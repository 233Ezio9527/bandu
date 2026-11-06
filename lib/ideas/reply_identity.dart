/// Creation stamps survive ID remapping. An unavailable selection stays
/// unavailable until the user explicitly chooses another branch.
class ReplyDraftIdentity {
  const ReplyDraftIdentity({
    this.parentCreated,
    this.editCreated,
    this.unavailable = false,
  });
  final String? parentCreated, editCreated;
  final bool unavailable;
  Map<String, Object?> toJson({bool forceUnavailable = false}) => {
    if (parentCreated != null) 'parentCreated': parentCreated,
    if (editCreated != null) 'editCreated': editCreated,
    if (unavailable || forceUnavailable) 'unavailable': true,
  };
  factory ReplyDraftIdentity.decode(Map value, {int? parentId, int? editId}) {
    final parent = value['parentCreated'],
        edit = value['editCreated'],
        unavailable = value['unavailable'];
    bool stamp(Object? v) =>
        v == null || (v is String && v.isNotEmpty && v.length <= 100);
    if (!stamp(parent) ||
        !stamp(edit) ||
        (parent != null && parentId == null) ||
        (edit != null && editId == null) ||
        (unavailable != null && unavailable is! bool)) {
      throw StateError('追问草稿的分支身份无效');
    }
    return ReplyDraftIdentity(
      parentCreated: parent as String?,
      editCreated: edit as String?,
      unavailable: unavailable == true,
    );
  }
}

typedef ReplyParentIdentity = ({
  int bookId,
  int? ideaId,
  String kind,
  String created,
});
typedef ReplyEditIdentity = ({int runId, String created});

/// Pure binding: persistence is an explicit caller-owned operation.
ReplyDraftIdentity bindReplyDraftIdentity(
  ReplyDraftIdentity identity, {
  required int? parentId,
  int? editId,
  required int? ownerBookId,
  required int? ownerIdeaId,
  required String kind,
  required ReplyParentIdentity? parent,
  ReplyEditIdentity? edit,
  bool allowUnstamped = true,
}) {
  if (identity.unavailable || parentId == null) return identity;
  final parentValid =
      parent != null &&
      ownerBookId != null &&
      parent.bookId == ownerBookId &&
      parent.ideaId == ownerIdeaId &&
      parent.kind == kind &&
      parent.created.isNotEmpty &&
      parent.created.length <= 100 &&
      (identity.parentCreated == null
          ? allowUnstamped
          : identity.parentCreated == parent.created);
  final editValid =
      editId == null ||
      (edit != null &&
          edit.runId == parentId &&
          edit.created.isNotEmpty &&
          edit.created.length <= 100 &&
          (identity.editCreated == null ||
              identity.editCreated == edit.created));
  if (!parentValid || !editValid) {
    return ReplyDraftIdentity(
      parentCreated: identity.parentCreated,
      editCreated: identity.editCreated,
      unavailable: true,
    );
  }
  return ReplyDraftIdentity(
    parentCreated: parent.created,
    editCreated: editId == null ? null : edit!.created,
  );
}
