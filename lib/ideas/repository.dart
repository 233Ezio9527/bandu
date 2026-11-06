import 'dart:convert';

import 'package:drift/drift.dart';

import '../data/reader_store.dart';
import '../core/draft_write_queue.dart';
import 'attachment.dart';
import 'edit_draft.dart';

class Idea {
  const Idea(
    this.id,
    this.bookId,
    this.bookTitle,
    this.body,
    this.tags,
    this.created,
    this.explanationId,
    this.excerpt, {
    this.title = '',
    this.favorite = false,
    this.deleted = false,
    this.updated = '',
    this.attachments = const [],
  });
  final int id, bookId;
  final String bookTitle, body, excerpt, created;
  final List<String> tags;
  final int? explanationId;
  final String title, updated;
  final bool favorite, deleted;
  final List<IdeaAttachment> attachments;
  Map<String, Object?> snapshot() => {
    'id': id,
    'book': bookId,
    'body': body,
    'title': title,
    'tags': tags,
    'explanation': explanationId,
    'excerpt': excerpt,
    if (attachments.isNotEmpty)
      'attachments': attachments.map((a) => a.toJson()).toList(),
  };
}

class IdeaRun {
  const IdeaRun(
    this.id,
    this.bookId,
    this.ideaId,
    this.parentId,
    this.kind,
    this.question,
    this.snapshot,
    this.settings,
    this.model,
    this.created,
    this.content,
    this.status,
    this.error,
    this.usage,
  );
  final int id, bookId;
  final int? ideaId, parentId, usage;
  final String kind,
      question,
      snapshot,
      settings,
      model,
      created,
      content,
      status,
      error;
}

/// Older discussions retain the exact note used then. Missing optional titles
/// in pre-0.31 snapshots mean an empty title, rather than a changed source.
bool ideaRunUsesCurrentNote(IdeaRun run, Idea note) {
  try {
    final snapshot = jsonDecode(run.snapshot) as Map;
    final notes = snapshot['notes'] as List;
    final old = notes
        .whereType<Map>()
        .where((n) => n['id'] == note.id)
        .firstOrNull;
    if (old == null) return false;
    return (old['title'] ?? '') == note.title &&
        old['body'] == note.body &&
        old['excerpt'] == note.excerpt &&
        old['explanation'] == note.explanationId &&
        jsonEncode(old['tags']) == jsonEncode(note.tags) &&
        jsonEncode(old['attachments'] ?? []) ==
            jsonEncode(note.attachments.map((a) => a.toJson()).toList());
  } catch (_) {
    return false;
  }
}

class IdeaRepository {
  IdeaRepository(this.store);
  final ReaderStore store;

  static List<String> tagsFrom(String value) {
    final tags = value
        .split(RegExp(r'[,，\n#]'))
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty)
        .toSet()
        .toList();
    if (tags.length > 12 || tags.any((t) => t.length > 30)) {
      throw StateError('最多 12 个标签，每个不超过 30 字符');
    }
    return tags;
  }

  Future<Idea> add(
    int bookId,
    String body,
    List<String> tags, {
    int? explanationId,
    String excerpt = '',
    String title = '',
    List<IdeaAttachment> attachments = const [],
  }) async {
    body = body.trim();
    if (body.isEmpty || body.length > 8000 || excerpt.length > 8000) {
      throw StateError('点子不能为空，点子与带入片段分别最多 8000 字符');
    }
    tags = tagsFrom(tags.join(','));
    title = _title(title);
    return store.transaction(() async {
      final context = await _validateAttachments(
        bookId,
        attachments,
        explanationId: explanationId,
        excerpt: excerpt,
      );
      final id = await store.customInsert(
        'INSERT INTO ideas(book_id,body,tags,created,explanation_id,excerpt,title,attachments) VALUES(?,?,?,?,?,?,?,?)',
        variables: [
          Variable(bookId),
          Variable(body),
          Variable(jsonEncode(tags)),
          Variable(DateTime.now().toIso8601String()),
          Variable(explanationId),
          Variable(excerpt),
          Variable(title),
          Variable(jsonEncode(context.map((a) => a.toJson()).toList())),
        ],
      );
      await _tags(id, tags);
      return (await byId(id))!;
    });
  }

  static String _title(String title) {
    title = title.trim();
    if (title.length > 120) throw StateError('标题最多 120 字符');
    return title;
  }

  Future<List<IdeaAttachment>> _validateAttachments(
    int bookId,
    List<IdeaAttachment> values, {
    int? explanationId,
    String excerpt = '',
  }) async {
    if (excerpt.length > 8000) throw StateError('解释片段最多 8000 字符');
    if (explanationId == null) {
      if (excerpt.isNotEmpty) throw StateError('解释片段缺少来源');
    } else {
      final origin = await store
          .customSelect(
            'SELECT book_id FROM ai_explanations WHERE id=?',
            variables: [Variable(explanationId)],
          )
          .getSingleOrNull();
      if (origin == null || origin.read<int>('book_id') != bookId) {
        throw StateError('带入的解释不属于这本书');
      }
    }
    final items = IdeaAttachment.decode(
      values.map((a) => a.toJson()).toList(),
      ownerBookId: bookId,
      hasLegacy: explanationId != null,
      legacyUnits: excerpt.length,
    );
    for (final item in items) {
      if (item.kind == 'ai') {
        final row = await store
            .customSelect(
              'SELECT book_id,start,end,source FROM ai_explanations WHERE id=?',
              variables: [Variable(item.explanationId!)],
            )
            .getSingleOrNull();
        if (row == null ||
            row.read<int>('book_id') != bookId ||
            row.read<int>('start') != item.start ||
            row.read<int>('end') != item.end ||
            IdeaAttachment.hash(row.read<String>('source')) !=
                item.sourceHash) {
          throw StateError('附带的 AI 片段出处不匹配');
        }
      }
      if (item.end > item.start) {
        final source = await store.selection(bookId, item.start, item.end);
        if (source.start != item.start ||
            source.end != item.end ||
            IdeaAttachment.hash(source.text) != item.sourceHash) {
          throw StateError('附带原文已不存在或来源不匹配');
        }
        if (item.kind == 'original' &&
            (await store.filterPolicy(bookId)).version == item.filterVersion &&
            source.displayText != item.text) {
          throw StateError('附带的原文片段与出处不一致');
        }
      }
    }
    return items;
  }

  Future<void> edit(
    int id, {
    required String title,
    required String body,
    required List<String> tags,
    List<IdeaAttachment>? attachments,
    bool removeLegacyContext = false,
    IdeaLegacyContext? legacyContext,
  }) => store.transaction(() async {
    final old = await byId(id);
    if (old == null || old.deleted) throw StateError('点子不存在或已删除，请先恢复');
    body = body.trim();
    title = _title(title);
    if (body.isEmpty || body.length > 8000) {
      throw StateError('点子不能为空且最多 8000 字符');
    }
    tags = tagsFrom(tags.join(','));
    if (removeLegacyContext && legacyContext != null) {
      throw StateError('上下文编辑参数冲突');
    }
    final explanation = removeLegacyContext
            ? null
            : legacyContext != null
            ? legacyContext.explanationId
            : old.explanationId,
        excerpt = removeLegacyContext
            ? ''
            : legacyContext?.excerpt ?? old.excerpt;
    final context = await _validateAttachments(
      old.bookId,
      attachments ?? old.attachments,
      explanationId: explanation,
      excerpt: excerpt,
    );
    final encodedContext = jsonEncode(context.map((a) => a.toJson()).toList());
    if (title == old.title &&
        body == old.body &&
        jsonEncode(tags) == jsonEncode(old.tags) &&
        explanation == old.explanationId &&
        excerpt == old.excerpt &&
        encodedContext ==
            jsonEncode(old.attachments.map((a) => a.toJson()).toList())) {
      return;
    }
    final now = DateTime.now().toIso8601String();
    await store.customStatement(
      'INSERT INTO idea_revisions(idea_id,title,body,tags,created,context) VALUES(?,?,?,?,?,?)',
      [
        id,
        old.title,
        old.body,
        jsonEncode(old.tags),
        old.updated.isEmpty ? old.created : old.updated,
        jsonEncode({
          'explanation': old.explanationId,
          'excerpt': old.excerpt,
          'attachments': old.attachments.map((a) => a.toJson()).toList(),
        }),
      ],
    );
    await store.customStatement(
      'UPDATE ideas SET title=?,body=?,tags=?,updated=?,explanation_id=?,excerpt=?,attachments=? WHERE id=?',
      [
        title,
        body,
        jsonEncode(tags),
        now,
        explanation,
        excerpt,
        encodedContext,
        id,
      ],
    );
    await _tags(id, tags);
  });

  Future<void> favorite(int id, bool value) => store.customStatement(
    'UPDATE ideas SET favorite=? WHERE id=?',
    [value ? 1 : 0, id],
  );

  /// Hide locally while retaining the original, revisions and discussion links.
  Future<void> archive(int id, bool value) => store.customStatement(
    'UPDATE ideas SET deleted=? WHERE id=?',
    [value ? 1 : 0, id],
  );

  Future<List<Map<String, Object?>>> revisions(int id, {int? before}) async =>
      (await store
              .customSelect(
                'SELECT id,title,body,tags,created,context FROM idea_revisions WHERE idea_id=? ${before == null ? '' : 'AND id<?'} ORDER BY id DESC LIMIT 20',
                variables: [Variable(id), if (before != null) Variable(before)],
              )
              .get())
          .map((r) => r.data)
          .toList();

  Future<void> _tags(int id, List<String> tags) async {
    await store.customStatement('DELETE FROM idea_tags WHERE idea_id=?', [id]);
    for (final tag in tags) {
      await store.customStatement('INSERT INTO idea_tags VALUES(?,?)', [
        id,
        tag,
      ]);
    }
  }

  Future<void> updateTags(int id, List<String> tags) async {
    final old = await byId(id);
    if (old == null) throw StateError('点子不存在');
    await edit(id, title: old.title, body: old.body, tags: tags);
  }

  static const _select =
      'SELECT i.*,b.title AS book_title FROM ideas i JOIN books b ON b.id=i.book_id';
  Idea _idea(QueryRow r) => Idea(
    r.read<int>('id'),
    r.read<int>('book_id'),
    r.read<String>('book_title'),
    r.read<String>('body'),
    (jsonDecode(r.read<String>('tags')) as List).cast<String>(),
    r.read<String>('created'),
    r.readNullable<int>('explanation_id'),
    r.read<String>('excerpt'),
    title: r.read<String>('title'),
    favorite: r.read<int>('favorite') != 0,
    deleted: r.read<int>('deleted') != 0,
    updated: r.read<String>('updated'),
    attachments: IdeaAttachment.decode(
      r.read<String>('attachments'),
      ownerBookId: r.read<int>('book_id'),
      hasLegacy: r.readNullable<int>('explanation_id') != null,
      legacyUnits: r.read<String>('excerpt').length,
    ),
  );
  Future<Idea?> byId(int id) async {
    final row = await store
        .customSelect('$_select WHERE i.id=?', variables: [Variable(id)])
        .getSingleOrNull();
    return row == null ? null : _idea(row);
  }

  /// Keyset pagination keeps memory independent of library size. LIKE uses an
  /// explicit escape: user wildcards are literal, not a hidden full-library query.
  Future<List<Idea>> list({
    int? bookId,
    int? before,
    String query = '',
    String tag = '',
    bool favoritesOnly = false,
    bool deleted = false,
  }) async {
    final literal = query
        .trim()
        .replaceAll('!', '!!')
        .replaceAll('%', '!%')
        .replaceAll('_', '!_');
    if (query.length > 200) throw StateError('查找词最多 200 字符');
    return (await store
            .customSelect(
              '''$_select WHERE i.deleted=? AND NOT EXISTS(SELECT 1 FROM book_library m WHERE m.book_id=i.book_id AND m.trashed<>0)
      ${favoritesOnly ? 'AND i.favorite=1' : ''}
      ${bookId == null ? '' : 'AND i.book_id=?'}
      ${before == null ? '' : 'AND i.id<?'}
      ${tag.isEmpty ? '' : 'AND EXISTS(SELECT 1 FROM idea_tags t WHERE t.idea_id=i.id AND t.tag=?)'}
      ${literal.isEmpty ? '' : "AND (i.body LIKE ? ESCAPE '!' OR b.title LIKE ? ESCAPE '!' OR i.title LIKE ? ESCAPE '!')"}
      ORDER BY i.id DESC LIMIT 20''',
              variables: [
                Variable(deleted ? 1 : 0),
                if (bookId != null) Variable(bookId),
                if (before != null) Variable(before),
                if (tag.isNotEmpty) Variable(tag),
                if (literal.isNotEmpty) ...[
                  Variable('%$literal%'),
                  Variable('%$literal%'),
                  Variable('%$literal%'),
                ],
              ],
            )
            .get())
        .map(_idea)
        .toList();
  }

  Future<String> draft(String name) async =>
      (await store
              .customSelect(
                'SELECT body FROM idea_drafts WHERE name=?',
                variables: [Variable(name)],
              )
              .getSingleOrNull())
          ?.read<String>('body') ??
      '';
  Future<void> saveDraft(String name, String body) => store.customStatement(
    'INSERT OR REPLACE INTO idea_drafts VALUES(?,?)',
    [name, body],
  );

  String _editDraftName(Idea owner) => 'edit:${owner.id}';

  /// IDs may be reused after permanent owner deletion. A queued editor must
  /// still belong to the same book and immutable note creation identity.
  Future<void> _requireEditOwner(
    Idea owner, {
    bool currentRevision = false,
  }) async {
    final row = await store
        .customSelect(
          'SELECT book_id,created,updated,deleted FROM ideas WHERE id=?',
          variables: [Variable(owner.id)],
        )
        .getSingleOrNull();
    if (row == null ||
        row.read<int>('book_id') != owner.bookId ||
        row.read<String>('created') != owner.created) {
      throw StateError('点子已不存在或所属记录已变化，未写入旧编辑草稿');
    }
    if (currentRevision &&
        (row.read<int>('deleted') != 0 ||
            row.read<String>('updated') != owner.updated)) {
      throw StateError('点子已被修改或删除，编辑草稿仍保留，请重新核对后保存');
    }
  }

  Future<String> readEditDraft(Idea owner) => DraftIoQueue.run(
    store,
    'idea-edit:${owner.id}',
    () => store.transaction(() async {
      await _requireEditOwner(owner);
      return draft(_editDraftName(owner));
    }),
  );

  /// Drafts preserve reader-authored work, including a stale canonical base or
  /// temporarily unavailable/removed context. They grant no source permission.
  Future<void> saveEditDraft(Idea owner, String encoded) =>
      DraftIoQueue.run(store, 'idea-edit:${owner.id}', () async {
        final value = IdeaEditDraft.decode(encoded, bookId: owner.bookId);
        if (value != null && value.baseCreated != owner.created) {
          throw StateError('编辑草稿不属于原点子，未写入');
        }
        await store.transaction(() async {
          await _requireEditOwner(owner);
          if (value == null) {
            await store.customStatement(
              'DELETE FROM idea_drafts WHERE name=?',
              [_editDraftName(owner)],
            );
          } else {
            await saveDraft(_editDraftName(owner), encoded);
          }
        });
      });

  Future<void> deleteEditDraft(Idea owner) => DraftIoQueue.run(
    store,
    'idea-edit:${owner.id}',
    () => store.transaction(() async {
      await _requireEditOwner(owner);
      await store.customStatement('DELETE FROM idea_drafts WHERE name=?', [
        _editDraftName(owner),
      ]);
    }),
  );

  /// One explicit save preserves the old canonical revision and clears this
  /// editor's draft atomically, after all earlier queued draft writes settle.
  Future<void> saveEditedIdea(
    Idea expectedOwner, {
    required String title,
    required String body,
    required List<String> tags,
    List<IdeaAttachment>? attachments,
    IdeaLegacyContext? legacyContext,
  }) => DraftIoQueue.run(
    store,
    'idea-edit:${expectedOwner.id}',
    () => store.transaction(() async {
      await _requireEditOwner(expectedOwner, currentRevision: true);
      await edit(
        expectedOwner.id,
        title: title,
        body: body,
        tags: tags,
        attachments: attachments,
        legacyContext: legacyContext,
      );
      await store.customStatement('DELETE FROM idea_drafts WHERE name=?', [
        _editDraftName(expectedOwner),
      ]);
    }),
  );
  Future<void> recoverInterrupted() => store.customStatement(
    "UPDATE idea_runs SET status='paused',error='上次生成中断，请手动重新生成；原输出保留' WHERE status='running'",
  );
  IdeaRun _run(QueryRow r) => IdeaRun(
    r.read<int>('id'),
    r.read<int>('book_id'),
    r.readNullable<int>('idea_id'),
    r.readNullable<int>('parent_id'),
    r.read<String>('kind'),
    r.read<String>('question'),
    r.read<String>('snapshot'),
    r.read<String>('settings'),
    r.read<String>('model'),
    r.read<String>('created'),
    r.read<String>('content'),
    r.read<String>('status'),
    r.read<String>('error'),
    r.readNullable<int>('usage'),
  );
  Future<IdeaRun?> run(int id) async {
    final r = await store
        .customSelect(
          'SELECT * FROM idea_runs WHERE id=?',
          variables: [Variable(id)],
        )
        .getSingleOrNull();
    return r == null ? null : _run(r);
  }

  Future<List<IdeaRun>> runs(int bookId, {int? ideaId, int? before}) async =>
      (await store
              .customSelect(
                '''SELECT * FROM idea_runs WHERE book_id=?
      ${ideaId == null ? "AND kind='summary'" : 'AND idea_id=?'}
      ${before == null ? '' : 'AND id<?'} ORDER BY id DESC LIMIT 20''',
                variables: [
                  Variable(bookId),
                  if (ideaId != null) Variable(ideaId),
                  if (before != null) Variable(before),
                ],
              )
              .get())
          .map(_run)
          .toList();

  Future<IdeaRun> createRun({
    required int bookId,
    int? ideaId,
    int? parentId,
    required String kind,
    required String question,
    required String snapshot,
    required String settings,
    required String model,
  }) async {
    final id = await store.customInsert(
      '''INSERT INTO idea_runs
      (book_id,idea_id,parent_id,kind,question,snapshot,settings,model,created)
      VALUES(?,?,?,?,?,?,?,?,?)''',
      variables: [
        Variable(bookId),
        Variable(ideaId),
        Variable(parentId),
        Variable(kind),
        Variable(question),
        Variable(snapshot),
        Variable(settings),
        Variable(model),
        Variable(DateTime.now().toIso8601String()),
      ],
    );
    return (await run(id))!;
  }

  Future<void> output(
    int id,
    String content,
    String status,
    String error,
    int? usage,
  ) => store.customStatement(
    'UPDATE idea_runs SET content=?,status=?,error=?,usage=? WHERE id=?',
    [content, status, error, usage, id],
  );
}
