import 'dart:convert';

import 'package:bandu_reader/data/reply_draft_normalization.dart';
import 'package:bandu_reader/ideas/discussion_draft.dart';
import 'package:bandu_reader/ideas/reply_identity.dart';
import 'package:bandu_reader/ideas/summary_context.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart';

const _parentCreated = '2026-11-03T00:00:00.000001';
const _editCreated = '2026-11-03T00:00:00.000002';
const _differentCreated = '2026-11-03T00:00:00.000003';
const _text = '  retained text\nsecond line 🦊  ';

/// Metadata-only schema: no generated content column exists to be queried.
Database _database({Set<String> missing = const {}}) {
  final db = sqlite3.openInMemory();
  for (final entry in {
    'books': 'id INTEGER PRIMARY KEY',
    'ideas': 'id INTEGER PRIMARY KEY,book_id INTEGER NOT NULL',
    'idea_runs': 'id INTEGER PRIMARY KEY,book_id INTEGER NOT NULL,idea_id INTEGER,kind TEXT NOT NULL,created TEXT NOT NULL',
    'idea_summary_edits':
        'id INTEGER PRIMARY KEY,run_id INTEGER NOT NULL,created TEXT NOT NULL',
    'idea_drafts': 'name TEXT PRIMARY KEY,body TEXT NOT NULL',
  }.entries) {
    if (!missing.contains(entry.key)) {
      db.execute('CREATE TABLE ${entry.key}(${entry.value})');
    }
  }
  addTearDown(db.close);
  return db;
}

void _owners(Database db) {
  db.execute('INSERT INTO books VALUES(1),(2)');
  db.execute('INSERT INTO ideas VALUES(1,1),(2,2)');
}

void _run(
  Database db,
  int id, {
  int book = 1,
  int? idea,
  String kind = 'summary',
  String created = _parentCreated,
}) {
  db.execute('INSERT INTO idea_runs VALUES(?,?,?,?,?)', [
    id,
    book,
    idea,
    kind,
    created,
  ]);
}

void _draft(Database db, String name, String body, {int? rowid}) {
  if (rowid == null) {
    db.execute('INSERT INTO idea_drafts(name,body) VALUES(?,?)', [name, body]);
  } else {
    db.execute('INSERT INTO idea_drafts(rowid,name,body) VALUES(?,?,?)', [
      rowid,
      name,
      body,
    ]);
  }
}

String _body(Database db, String name) =>
    db.select('SELECT body FROM idea_drafts WHERE name=?', [
          name,
        ]).single['body']
        as String;

void main() {
  test('old private schemas missing reply-related tables do not query absent tables', () {
    normalizeReplyDraftIdentitiesInPrivateSnapshot(
      _database(missing: {'idea_drafts'}),
    );
    final bare = _database(
      missing: {'books', 'ideas', 'idea_runs', 'idea_summary_edits'},
    );
    _draft(
      bare,
      'summary:1',
      const SummaryReplyDraft(_text, parentId: 5, editId: 9).encode(),
    );
    normalizeReplyDraftIdentitiesInPrivateSnapshot(bare);
    final normalized = SummaryReplyDraft.decode(_body(bare, 'summary:1'));
    expect(normalized.identity.unavailable, true);
    expect(
      (normalized.text, normalized.parentId, normalized.editId),
      (_text, 5, 9),
    );

    for (final missing in [
      'books',
      'ideas',
      'idea_runs',
      'idea_summary_edits',
    ]) {
      final db = _database(missing: {missing});
      if (missing != 'books') {
        db.execute('INSERT INTO books VALUES(1)');
      }
      if (missing != 'ideas') {
        db.execute('INSERT INTO ideas VALUES(1,1)');
      }
      if (missing != 'idea_runs') {
        _run(db, 5);
        _run(db, 6, kind: 'discussion', idea: 1);
      }
      if (missing != 'idea_summary_edits') {
        db.execute('INSERT INTO idea_summary_edits VALUES(9,5,?)', [
          _editCreated,
        ]);
      }
      final discussion = missing == 'ideas';
      final name = discussion ? 'reply:1' : 'summary:1';
      _draft(
        db,
        name,
        discussion
            ? const DiscussionReplyDraft(
                _text,
                parentId: 6,
                identity: ReplyDraftIdentity(parentCreated: _parentCreated),
              ).encode()
            : const SummaryReplyDraft(_text, parentId: 5, editId: 9).encode(),
      );
      expect(
        () => normalizeReplyDraftIdentitiesInPrivateSnapshot(db),
        returnsNormally,
        reason: missing,
      );
      final value = jsonDecode(_body(db, name)) as Map;
      expect(value['text'], _text);
      expect(value['unavailable'], true, reason: missing);
    }
  });

  test(
    'normalization visits negative and zero rowids and pages across zero',
    () {
      final db = _database();
      for (var index = 1; index <= 25; index++) {
        db.execute('INSERT INTO books VALUES(?)', [index]);
        _run(db, 100 + index, book: index, created: 'stamp-$index');
        _draft(
          db,
          'summary:$index',
          SummaryReplyDraft(_text, parentId: 100 + index).encode(),
          rowid: index - 20,
        );
      }
      normalizeReplyDraftIdentitiesInPrivateSnapshot(db);
      expect(
        db.select('SELECT rowid FROM idea_drafts WHERE rowid IN (-7,0)'),
        hasLength(2),
      );
      for (var index = 1; index <= 25; index++) {
        final draft = SummaryReplyDraft.decode(_body(db, 'summary:$index'));
        expect(draft.text, _text);
        expect(draft.identity.parentCreated, 'stamp-$index');
        expect(draft.identity.unavailable, false);
      }
    },
  );

  test('valid old summary binds existing parent and edit without reading generated content', () {
    final db = _database();
    _owners(db);
    _run(db, 5);
    db.execute('INSERT INTO idea_summary_edits VALUES(9,5,?)', [_editCreated]);
    _draft(
      db,
      'summary:1',
      const SummaryReplyDraft(_text, parentId: 5, editId: 9).encode(),
    );
    normalizeReplyDraftIdentitiesInPrivateSnapshot(db);
    final draft = SummaryReplyDraft.decode(_body(db, 'summary:1'));
    expect((draft.text, draft.parentId, draft.editId), (_text, 5, 9));
    expect(
      (draft.identity.parentCreated, draft.identity.editCreated),
      (_parentCreated, _editCreated),
    );
    expect(draft.identity.unavailable, false);
  });

  test(
    'missing summary parent remains unavailable after the same ID is inserted',
    () {
      final db = _database();
      _owners(db);
      _draft(
        db,
        'summary:1',
        const SummaryReplyDraft(_text, parentId: 999).encode(),
      );
      normalizeReplyDraftIdentitiesInPrivateSnapshot(db);
      final before = _body(db, 'summary:1');
      expect(SummaryReplyDraft.decode(before).identity.unavailable, true);
      _run(db, 999);
      normalizeReplyDraftIdentitiesInPrivateSnapshot(db);
      expect(_body(db, 'summary:1'), before);
      expect(SummaryReplyDraft.decode(before).text, _text);
      expect(SummaryReplyDraft.decode(before).parentId, 999);
    },
  );

  test('missing summary edit remains unavailable after the same edit ID is inserted', () {
    final db = _database();
    _owners(db);
    _run(db, 5);
    _draft(
      db,
      'summary:1',
      const SummaryReplyDraft(_text, parentId: 5, editId: 999).encode(),
    );
    normalizeReplyDraftIdentitiesInPrivateSnapshot(db);
    final before = _body(db, 'summary:1');
    expect(SummaryReplyDraft.decode(before).identity.unavailable, true);
    db.execute('INSERT INTO idea_summary_edits VALUES(999,5,?)', [
      _editCreated,
    ]);
    normalizeReplyDraftIdentitiesInPrivateSnapshot(db);
    expect(_body(db, 'summary:1'), before);
    expect(SummaryReplyDraft.decode(before).editId, 999);
  });

  test('nonnull discussion without a creation stamp fails closed despite a current matching row', () {
    final db = _database();
    _owners(db);
    _run(db, 6, idea: 1, kind: 'discussion');
    _draft(
      db,
      'reply:1',
      jsonEncode({'format': 'bandu-idea-reply-v1', 'text': _text, 'parent': 6}),
    );
    normalizeReplyDraftIdentitiesInPrivateSnapshot(db);
    final draft = DiscussionReplyDraft.decode(_body(db, 'reply:1'));
    expect(draft.unavailable, true);
    expect((draft.text, draft.parentId), (_text, 6));
    expect(draft.identity.parentCreated, isNull);
  });

  test('matching stamped discussion is available and remains byte-stable', () {
    final db = _database();
    _owners(db);
    _run(db, 6, idea: 1, kind: 'discussion');
    final body = const DiscussionReplyDraft(
      _text,
      parentId: 6,
      identity: ReplyDraftIdentity(parentCreated: _parentCreated),
    ).encode();
    _draft(db, 'reply:1', body);
    normalizeReplyDraftIdentitiesInPrivateSnapshot(db);
    expect(_body(db, 'reply:1'), body);
    expect(DiscussionReplyDraft.decode(body).unavailable, false);
  });

  test('foreign owner or wrong kind never binds a stamped discussion', () {
    for (final variant in ['book', 'idea', 'kind']) {
      final db = _database();
      _owners(db);
      _run(
        db,
        6,
        book: variant == 'book' ? 2 : 1,
        idea: variant == 'idea' ? 2 : 1,
        kind: variant == 'kind' ? 'summary' : 'discussion',
      );
      _draft(
        db,
        'reply:1',
        const DiscussionReplyDraft(
          _text,
          parentId: 6,
          identity: ReplyDraftIdentity(parentCreated: _parentCreated),
        ).encode(),
      );
      normalizeReplyDraftIdentitiesInPrivateSnapshot(db);
      final draft = DiscussionReplyDraft.decode(_body(db, 'reply:1'));
      expect(draft.unavailable, true, reason: variant);
      expect(draft.identity.parentCreated, _parentCreated);
      expect((draft.text, draft.parentId), (_text, 6));
    }
  });

  test('summary parent owner and edit ownership are checked', () {
    for (final variant in ['book', 'idea', 'kind', 'edit']) {
      final db = _database();
      _owners(db);
      _run(
        db,
        5,
        book: variant == 'book' ? 2 : 1,
        idea: variant == 'idea' ? 1 : null,
        kind: variant == 'kind' ? 'discussion' : 'summary',
      );
      db.execute('INSERT INTO idea_summary_edits VALUES(9,?,?)', [
        variant == 'edit' ? 99 : 5,
        _editCreated,
      ]);
      _draft(
        db,
        'summary:1',
        const SummaryReplyDraft(_text, parentId: 5, editId: 9).encode(),
      );
      normalizeReplyDraftIdentitiesInPrivateSnapshot(db);
      final draft = SummaryReplyDraft.decode(_body(db, 'summary:1'));
      expect(draft.identity.unavailable, true, reason: variant);
      expect((draft.text, draft.parentId, draft.editId), (_text, 5, 9));
    }
  });

  test('different creation stamps do not replace the saved parent or edit identity', () {
    for (final editMismatch in [false, true]) {
      final db = _database();
      _owners(db);
      _run(db, 5, created: editMismatch ? _parentCreated : _differentCreated);
      db.execute('INSERT INTO idea_summary_edits VALUES(9,5,?)', [
        editMismatch ? _differentCreated : _editCreated,
      ]);
      _draft(
        db,
        'summary:1',
        const SummaryReplyDraft(
          _text,
          parentId: 5,
          editId: 9,
          identity: ReplyDraftIdentity(
            parentCreated: _parentCreated,
            editCreated: _editCreated,
          ),
        ).encode(),
      );
      normalizeReplyDraftIdentitiesInPrivateSnapshot(db);
      final draft = SummaryReplyDraft.decode(_body(db, 'summary:1'));
      expect(draft.identity.unavailable, true);
      expect(
        (draft.identity.parentCreated, draft.identity.editCreated),
        (_parentCreated, _editCreated),
      );
    }
  });

  test('plain and old reserved-summary-tagged reply bytes remain opaque and unchanged', () {
    final db = _database(
      missing: {'books', 'ideas', 'idea_runs', 'idea_summary_edits'},
    );
    final values = {
      'reply:1': '  ordinary text\r\n🦊  ',
      'reply:2': ' { "format":"bandu-summary-reply-v1", "text":"literal", "parent":5, "edit":9 }\n',
      'reply:3': '{"id":99,"context":{"parent":5}}',
      'summary:1': 'plain summary text\n',
      'new:1:0': 'not part of reply normalization',
    };
    for (final entry in values.entries) {
      _draft(db, entry.key, entry.value);
    }
    normalizeReplyDraftIdentitiesInPrivateSnapshot(db);
    for (final entry in values.entries) {
      expect(_body(db, entry.key), entry.value);
    }
  });

  test(
    'explicit null selection stays fresh without binding a default parent',
    () {
      final db = _database(
        missing: {'books', 'ideas', 'idea_runs', 'idea_summary_edits'},
      );
      _draft(db, 'reply:1', const DiscussionReplyDraft(_text).encode());
      _draft(db, 'summary:1', const SummaryReplyDraft(_text).encode());
      normalizeReplyDraftIdentitiesInPrivateSnapshot(db);
      final discussion = DiscussionReplyDraft.decode(_body(db, 'reply:1'));
      final summary = SummaryReplyDraft.decode(_body(db, 'summary:1'));
      expect(
        (discussion.parentId, discussion.unavailable, discussion.hasSelection),
        (null, false, true),
      );
      expect(
        (summary.parentId, summary.editId, summary.identity.unavailable),
        (null, null, false),
      );
    },
  );

  test(
    'normalizing an already bound or unavailable snapshot is idempotent',
    () {
      final db = _database();
      _owners(db);
      _run(db, 5);
      _draft(
        db,
        'summary:1',
        const SummaryReplyDraft(_text, parentId: 5).encode(),
      );
      _draft(
        db,
        'summary:2',
        const SummaryReplyDraft('missing text', parentId: 999).encode(),
      );
      _draft(db, 'reply:1', '  untouched legacy  ');
      normalizeReplyDraftIdentitiesInPrivateSnapshot(db);
      Map<String, String> snapshot() => {
        for (final row in db.select(
          'SELECT name,body FROM idea_drafts ORDER BY name',
        ))
          row['name'] as String: row['body'] as String,
      };
      final before = snapshot();
      normalizeReplyDraftIdentitiesInPrivateSnapshot(db);
      normalizeReplyDraftIdentitiesInPrivateSnapshot(db);
      expect(snapshot(), before);
    },
  );
}
