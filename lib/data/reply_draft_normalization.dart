import 'package:sqlite3/sqlite3.dart';

import '../ideas/reply_identity.dart';
import '../ideas/reply_draft_binding.dart';

/// Explicit mutation of a private VACUUM/inspection/prepared snapshot only.
/// Never called by public data validation or against the active library.
void normalizeReplyDraftIdentitiesInPrivateSnapshot(Database db) {
  bool table(String name) => db.select(
    "SELECT 1 FROM sqlite_master WHERE type='table' AND name=?",
    [name],
  ).isNotEmpty;
  if (!table('idea_drafts')) return;
  final hasRuns = table('idea_runs'),
      hasEdits = table('idea_summary_edits'),
      hasIdeas = table('ideas'),
      hasBooks = table('books');
  int? cursor;
  while (true) {
    final rows = db.select(
      "SELECT rowid rid,name,CASE WHEN typeof(body)='text' AND length(CAST(body AS BLOB))<=1024000 THEN body END body FROM idea_drafts ${cursor == null ? '' : 'WHERE rowid>?'} ORDER BY rowid LIMIT 20",
      [?cursor],
    );
    if (rows.isEmpty) return;
    for (final row in rows) {
      cursor = row['rid'] as int;
      final name = row['name'];
      if (name is! String ||
          (!name.startsWith('reply:') && !name.startsWith('summary:')))
      {
        continue;
      }
      final body = row['body'];
      if (body is! String) throw const FormatException('追问草稿格式无效或过大');
      try {
        final draft = ReplyDraftBinding.parse(name, body);
        if (draft == null) continue;
        final owner = draft.isDiscussion
            ? (hasIdeas
                  ? db.select('SELECT book_id AS book FROM ideas WHERE id=?', [
                      draft.ownerId,
                    ])
                  : <Row>[])
            : (hasBooks
                  ? db.select('SELECT id AS book FROM books WHERE id=?', [
                      draft.ownerId,
                    ])
                  : <Row>[]);
        final parents = !hasRuns || draft.parentId == null
            ? <Row>[]
            : db.select(
                'SELECT book_id,idea_id,kind,created FROM idea_runs WHERE id=?',
                [draft.parentId],
              );
        final edits = !hasEdits || draft.editId == null
            ? <Row>[]
            : db.select(
                'SELECT run_id,created FROM idea_summary_edits WHERE id=?',
                [draft.editId],
              );
        final parent = parents.isEmpty ? null : parents.single;
        final edit = edits.isEmpty ? null : edits.single;
        final ReplyParentIdentity? parentIdentity = parent == null
            ? null
            : (
                bookId: parent['book_id'] as int,
                ideaId: parent['idea_id'] as int?,
                kind: parent['kind'] as String,
                created: parent['created'] as String,
              );
        final ReplyEditIdentity? editIdentity = edit == null
            ? null
            : (
                runId: edit['run_id'] as int,
                created: edit['created'] as String,
              );
        final normalized = draft.bind(
          ownerBookId: owner.isEmpty ? null : owner.single['book'] as int,
          parent: parentIdentity,
          edit: editIdentity,
        );
        if (normalized != body) {
          db.execute('UPDATE idea_drafts SET body=? WHERE rowid=?', [
            normalized,
            cursor,
          ]);
        }
      } on StateError {
        throw const FormatException('追问草稿的分支身份无效');
      }
    }
  }
}
