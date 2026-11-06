import 'dart:convert';

import 'package:sqlite3/sqlite3.dart';

import 'attachment.dart';
import 'cross_book_scope.dart';
import 'revision_context.dart';
import '../data/reader_store.dart' show SummaryEdit;
import 'reader_edit_origin.dart';
import 'repository.dart';
import 'edit_draft.dart';
import 'summary_context.dart';
import 'discussion_draft.dart';

/// Bounded structural validation. Missing historical AI records remain portable;
/// they never receive a generation permission from restoration.
void validateIdeaContexts(Database db) {
  for (final entry in {
    'ideas': 'attachments',
    'idea_revisions': 'context',
  }.entries) {
    if (!db
        .select('PRAGMA table_info(${entry.key})')
        .any((row) => row['name'] == entry.value)) {
      throw const FormatException('备份缺少点子上下文结构');
    }
    if (db
        .select(
          'SELECT 1 FROM ${entry.key} WHERE typeof(${entry.value})<>\'text\' OR length(CAST(${entry.value} AS BLOB))>480000 LIMIT 1',
        )
        .isNotEmpty) {
      throw const FormatException('备份中的点子上下文过大或类型无效');
    }
  }
  void context(Map row, int book) {
    final legacy = row['explanation'];
    final excerpt = row['excerpt'] ?? '';
    if (legacy != null && (legacy is! int || legacy <= 0) ||
        excerpt is! String ||
        excerpt.length > 8000 ||
        legacy == null && excerpt.isNotEmpty) {
      throw const FormatException('点子上下文的旧解释出处无效');
    }
    IdeaAttachment.decode(
      row['attachments'],
      ownerBookId: book,
      hasLegacy: legacy != null,
      legacyUnits: excerpt.length,
    );
  }

  try {
    var last = 0;
    while (true) {
      final rows = db.select(
        'SELECT id,book_id,explanation_id,excerpt,attachments FROM ideas WHERE id>? ORDER BY id LIMIT 20',
        [last],
      );
      if (rows.isEmpty) break;
      for (final row in rows) {
        last = row['id'] as int;
        context({
          'explanation': row['explanation_id'],
          'excerpt': row['excerpt'],
          'attachments': row['attachments'],
        }, row['book_id'] as int);
      }
    }
    last = 0;
    while (true) {
      final rows = db.select(
        'SELECT v.id,v.context,i.book_id FROM idea_revisions v LEFT JOIN ideas i ON i.id=v.idea_id WHERE v.id>? ORDER BY v.id LIMIT 20',
        [last],
      );
      if (rows.isEmpty) break;
      for (final row in rows) {
        last = row['id'] as int;
        if (row['book_id'] is! int) throw const FormatException('旧点子版本缺少所属书');
        IdeaRevisionContext.decode(
          row['context'],
          bookId: row['book_id'] as int,
        );
      }
    }
    if (db
        .select(
          "SELECT 1 FROM idea_runs WHERE typeof(snapshot)<>'text' OR length(CAST(snapshot AS BLOB))>1024000 LIMIT 1",
        )
        .isNotEmpty) {
      throw const FormatException('灵感历史快照过大');
    }
    last = 0;
    while (true) {
      final rows = db.select(
        'SELECT id,book_id,idea_id,parent_id,kind,snapshot FROM idea_runs WHERE id>? ORDER BY id LIMIT 20',
        [last],
      );
      if (rows.isEmpty) break;
      for (final row in rows) {
        last = row['id'] as int;
        final encoded = row['snapshot'] as String;
        if (encoded.length > 256000) throw const FormatException('灵感历史快照过大');
        final snapshot = jsonDecode(encoded);
        if (snapshot is! Map) throw const FormatException('灵感历史快照格式无效');
        IdeaRun identity(Map<String, Object?> value) => IdeaRun(
          value['id'] as int,
          value['book_id'] as int,
          value['idea_id'] as int?,
          value['parent_id'] as int?,
          value['kind'] as String,
          '',
          value['snapshot'] as String,
          '',
          '',
          '',
          '',
          '',
          '',
          null,
        );
        final run = identity(row);
        if (readerEditOriginRequested(run)) {
          validateReaderEditOriginShape(run);
          final frozen = summaryReaderEdit(run)!;
          final parent = db.select(
            'SELECT id,book_id,idea_id,parent_id,kind,snapshot FROM idea_runs WHERE id=?',
            [run.parentId],
          );
          final edit = db.select(
            'SELECT id,run_id,body,created FROM idea_summary_edits WHERE id=?',
            [frozen['id']],
          );
          final removed = db.select(
            "SELECT 1 FROM removed_generated WHERE kind='idea_run' AND row_id=? AND book_id=?",
            [run.parentId, run.bookId],
          );
          validateReaderEditOriginEvidence(
            run,
            parent.isEmpty ? null : identity(parent.single),
            edit.isEmpty
                ? null
                : SummaryEdit(
                    edit.single['id'] as int,
                    edit.single['run_id'] as int,
                    edit.single['body'] as String,
                    edit.single['created'] as String,
                  ),
            parentRemoved: removed.isNotEmpty,
          );
        }
        final books = crossBookScope(snapshot, row['book_id'] as int);
        final notes = snapshot['notes'];
        // Legacy history may lack stable source metadata. Preserve it as an
        // unverified local snapshot; current display/dispatch checks still fold it.
        if (books.isEmpty &&
            (notes is! List ||
                !notes.whereType<Map>().any(
                  (note) => note.containsKey('attachments'),
                ))) {
          continue;
        }
        if (notes is! List || notes.isEmpty || notes.length > 20) {
          throw const FormatException('灵感历史缺少点子快照');
        }
        if (books.isNotEmpty && row['kind'] != 'summary') {
          throw const FormatException('跨书记录不是总结');
        }
        final seen = <int>{};
        for (final note in notes) {
          if (note is! Map ||
              note['book'] is! int ||
              (books.isEmpty
                  ? note['book'] != row['book_id']
                  : !books.containsKey(note['book']))) {
            throw const FormatException('灵感历史的来源书不匹配');
          }
          seen.add(note['book'] as int);
          context(note, note['book'] as int);
        }
        if (books.isNotEmpty && seen.length != books.length) {
          throw const FormatException('跨书记录来源不完整');
        }
      }
    }
    if (db
        .select(
          "SELECT 1 FROM idea_drafts WHERE name LIKE 'reply:%' AND (typeof(body)<>'text' OR length(CAST(body AS BLOB))>600000) LIMIT 1",
        )
        .isNotEmpty) {
      throw const FormatException('点子追问草稿过大或类型无效');
    }
    int? replyCursor;
    while (true) {
      final rows = db.select(
        "SELECT rowid rid,body FROM idea_drafts WHERE name LIKE 'reply:%' ${replyCursor == null ? '' : 'AND rowid>?'} ORDER BY rowid LIMIT 20",
        [?replyCursor],
      );
      if (rows.isEmpty) break;
      for (final row in rows) {
        replyCursor = row['rid'] as int;
        DiscussionReplyDraft.decode(row['body'] as String);
      }
    }
    if (db
        .select(
          "SELECT 1 FROM idea_drafts WHERE name LIKE 'new:%' AND (typeof(body)<>'text' OR length(CAST(body AS BLOB))>600000) LIMIT 1",
        )
        .isNotEmpty) {
      throw const FormatException('点子草稿过大');
    }
    last = 0;
    while (true) {
      final rows = db.select(
        "SELECT rowid rid,name,body FROM idea_drafts WHERE name LIKE 'new:%' AND rowid>? ORDER BY rowid LIMIT 20",
        [last],
      );
      if (rows.isEmpty) break;
      for (final row in rows) {
        last = row['rid'] as int;
        if (row['body'] == '') continue;
        Object? draft;
        try {
          draft = jsonDecode(row['body'] as String);
        } on FormatException {
          // Original versions also stored plain text drafts. Restoration does
          // not invent context metadata or permission for those records.
          continue;
        }
        if (draft is! Map || !draft.containsKey('context')) continue;
        final book = int.tryParse(
          (row['name'] as String).split(':').elementAtOrNull(1) ?? '',
        );
        if (book == null || book <= 0) {
          throw const FormatException('点子草稿格式无效');
        }
        IdeaRevisionContext.decode(draft['context'], bookId: book);
      }
    }
    if (db
        .select(
          "SELECT 1 FROM idea_drafts WHERE name LIKE 'edit:%' AND (typeof(body)<>'text' OR length(CAST(body AS BLOB))>600000) LIMIT 1",
        )
        .isNotEmpty) {
      throw const FormatException('点子编辑草稿过大或类型无效');
    }
    last = 0;
    while (true) {
      final rows = db.select(
        "SELECT d.rowid rid,d.name,d.body,i.book_id,i.created FROM idea_drafts d LEFT JOIN ideas i ON d.name='edit:'||i.id WHERE d.name LIKE 'edit:%' AND d.rowid>? ORDER BY d.rowid LIMIT 20",
        [last],
      );
      if (rows.isEmpty) break;
      for (final row in rows) {
        last = row['rid'] as int;
        if (row['name'] is! String ||
            !RegExp(r'^edit:[1-9][0-9]*$').hasMatch(row['name'] as String) ||
            row['book_id'] is! int ||
            (row['book_id'] as int) <= 0 ||
            row['created'] is! String) {
          throw const FormatException('点子编辑草稿缺少有效的所属点子');
        }
        final draft = IdeaEditDraft.decode(
          row['body'] as String,
          bookId: row['book_id'] as int,
        );
        // A stale updated stamp is intentional recoverable user work. The
        // immutable creation stamp must still identify this exact note.
        if (draft != null && draft.baseCreated != row['created']) {
          throw const FormatException('点子编辑草稿的所属记录已变化');
        }
      }
    }
  } on FormatException {
    rethrow;
  } catch (_) {
    throw const FormatException('备份中的点子上下文或跨书来源无效');
  }
}
