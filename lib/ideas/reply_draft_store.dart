import 'package:drift/drift.dart' show Variable;

import 'repository.dart';
import 'reply_identity.dart';
import 'reply_draft_binding.dart';

/// The caller already owns this draft's DraftIoQueue domain. Bind and persist
/// in one transaction before a missing/foreign selection is presented to UI.
Future<String> bindStoredReplyDraft(
  IdeaRepository repository,
  String name,
) async {
  // Resolve potentially slow storage reads before taking the writer lock,
  // then compare with the current persisted value inside the transaction.
  final observed = await repository.draft(name);
  return repository.store.transaction(() async {
    final store = repository.store;
    final row = await store
        .customSelect(
          'SELECT body FROM idea_drafts WHERE name=?',
          variables: [Variable(name)],
        )
        .getSingleOrNull();
    final persisted = row?.read<String>('body') ?? '';
    final body = persisted == observed ? observed : persisted;
    final draft = ReplyDraftBinding.parse(name, body);
    if (draft == null) return body;
    final owner = await store
        .customSelect(
          draft.isDiscussion
              ? 'SELECT book_id AS book FROM ideas WHERE id=?'
              : 'SELECT id AS book FROM books WHERE id=?',
          variables: [Variable(draft.ownerId)],
        )
        .getSingleOrNull();
    final parent = draft.parentId == null
        ? null
        : await store
              .customSelect(
                'SELECT book_id,idea_id,kind,created FROM idea_runs WHERE id=?',
                variables: [Variable(draft.parentId!)],
              )
              .getSingleOrNull();
    final edit = draft.editId == null
        ? null
        : await store
              .customSelect(
                'SELECT run_id,created FROM idea_summary_edits WHERE id=?',
                variables: [Variable(draft.editId!)],
              )
              .getSingleOrNull();
    final ReplyParentIdentity? parentIdentity = parent == null
        ? null
        : (
            bookId: parent.read<int>('book_id'),
            ideaId: parent.readNullable<int>('idea_id'),
            kind: parent.read<String>('kind'),
            created: parent.read<String>('created'),
          );
    final ReplyEditIdentity? editIdentity = edit == null
        ? null
        : (
            runId: edit.read<int>('run_id'),
            created: edit.read<String>('created'),
          );
    final normalized = draft.bind(
      ownerBookId: owner?.read<int>('book'),
      parent: parentIdentity,
      edit: editIdentity,
    );
    if (normalized != body) await repository.saveDraft(name, normalized);
    return normalized;
  });
}
