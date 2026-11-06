import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/core/draft_write_queue.dart';
import 'package:bandu_reader/core/source_fingerprint.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/cleanup_references.dart';
import 'package:bandu_reader/data/generated_cleanup.dart';
import 'package:bandu_reader/data/generated_cleanup_commit.dart';
import 'package:bandu_reader/data/library_backup.dart';
import 'package:bandu_reader/data/library_content_usage.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/selective_restore.dart';
import 'package:bandu_reader/data/shelf_repository.dart';
import 'package:bandu_reader/data/source_cleanup.dart';
import 'package:bandu_reader/data/source_versions.dart';
import 'package:bandu_reader/ideas/attachment.dart';
import 'package:bandu_reader/ideas/edit_draft.dart';
import 'package:bandu_reader/ideas/repository.dart';
import 'package:bandu_reader/ideas/revision_context.dart';
import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart' show Variable;
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

const _text = '银狐🦊守桥。保留 #1 {"id":2} 的原始文字。';

IdeaEditDraft _draft(
  Idea owner, {
  String body = '未提交的个人正文 #1 {"id":2}',
  String title = '未提交标题',
  String rawTags = '人物，#桥\n尚未整理',
  IdeaRevisionContext? context,
}) => IdeaEditDraft(
  baseCreated: owner.created,
  baseUpdated: owner.updated,
  title: title,
  body: body,
  rawTags: rawTags,
  context:
      context ??
      IdeaRevisionContext((
        explanationId: owner.explanationId,
        excerpt: owner.excerpt,
      ), owner.attachments),
);

Future<int> _seed(
  ReaderStore store,
  Directory root,
  String name, [
  String text = _text,
]) async {
  final original = File(p.join(root.path, 'originals', '$name.txt'));
  await original.parent.create(recursive: true);
  await original.writeAsString(text);
  final book = await store.addBook(name, original.path);
  await store.addBlocks(book, [TextBlock(0, 0, text)]);
  await store.setState(book, 'ready');
  final bytes = utf8.encode(text);
  await store.saveOriginalFingerprint(
    book,
    '$name.txt',
    'txt',
    SourceFingerprint('${sha256.convert(bytes)}', bytes.length),
  );
  return book;
}

Future<int> _count(ReaderStore store, String table) async =>
    (await store.customSelect('SELECT count(*) n FROM $table').getSingle())
        .read<int>('n');

Future<AiExplanation> _origin(ReaderStore store, int book) async {
  const profile = ApiProfile(
    id: 'synthetic-offline',
    name: '离线',
    baseUrl: 'https://example.invalid',
    model: 'synthetic',
    isDefault: true,
  );
  const settings = CompanionSettings(profileId: 'synthetic-offline');
  final ai = AiRepository(store);
  await ai.saveProfile(profile);
  final explanation = (await ai.create(
    await store.selection(book, 0, 6),
    profile,
    settings,
  )).update(content: '已经存在的合成解释', status: 'complete');
  await ai.save(explanation);
  return explanation;
}

void main() {
  late Directory root;
  late ReaderStore store;
  late IdeaRepository notes;
  late int book;
  late Idea one;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('bandu-edit-draft-backend-');
    store = ReaderStore(File(p.join(root.path, 'reader.sqlite')));
    notes = IdeaRepository(store);
    book = await _seed(store, root, 'source');
    one = await notes.add(book, '正式正文', [], title: '正式标题');
  });
  tearDown(() async {
    await store.close();
    if (!p.equals(
          root.parent.absolute.path,
          Directory.systemTemp.absolute.path,
        ) ||
        !p.basename(root.path).startsWith('bandu-edit-draft-backend-')) {
      throw StateError('Unexpected owned edit-draft fixture');
    }
    await root.delete(recursive: true);
  });

  test('independent edit drafts coexist with composition and reply; no canonical or AI writes', () async {
    final two = await notes.add(book, '第二正式正文', []);
    await notes.saveDraft('new:$book:0', '写新点子');
    await notes.saveDraft('reply:${one.id}', '继续追问');
    final before = (await notes.byId(one.id))!;
    final first = _draft(one).encode(),
        second = _draft(two, body: '第二草稿').encode();
    await notes.saveEditDraft(one, first);
    await IdeaRepository(store).saveEditDraft(two, second);
    expect(await notes.readEditDraft(one), first);
    expect(await notes.readEditDraft(two), second);
    expect((await notes.byId(one.id))!.snapshot(), before.snapshot());
    expect((await notes.byId(one.id))!.updated, before.updated);
    expect(await notes.revisions(one.id), isEmpty);
    expect(await notes.draft('new:$book:0'), '写新点子');
    expect(await notes.draft('reply:${one.id}'), '继续追问');
    for (final table in ['ai_explanations', 'idea_runs', 'ai_usage_attempts']) {
      expect(await _count(store, table), 0, reason: table);
    }
    await notes.deleteEditDraft(one);
    expect(await notes.readEditDraft(one), isEmpty);
    expect(await notes.readEditDraft(two), second);
  });

  test('unfinished 16000-unit astral input survives; invalid canonical save preserves draft', () async {
    final body = '🦊' * 8000;
    expect(body.length, 16000);
    final encoded = _draft(
      one,
      body: body,
      title: '标' * 121,
      rawTags: '标' * 1000,
    ).encode();
    await notes.saveEditDraft(one, encoded);
    expect(
      IdeaEditDraft.decode(await notes.readEditDraft(one), bookId: book)!.body,
      body,
    );
    await expectLater(
      notes.saveEditedIdea(one, title: '', body: body, tags: []),
      throwsStateError,
    );
    expect(await notes.readEditDraft(one), encoded);
    expect((await notes.byId(one.id))!.body, one.body);
    expect(await notes.revisions(one.id), isEmpty);
  });

  test('explicit save atomically creates one old revision and clears only its own edit draft', () async {
    final two = await notes.add(book, '另一个正式点子', []);
    await notes.saveEditDraft(one, _draft(one).encode());
    final other = _draft(two).encode();
    await notes.saveEditDraft(two, other);
    await notes.saveDraft('reply:${one.id}', '追问原样');
    await notes.saveEditedIdea(one, title: '保存标题', body: '保存正文', tags: ['人物']);
    final current = (await notes.byId(one.id))!;
    expect(current.title, '保存标题');
    expect(current.body, '保存正文');
    expect(current.tags, ['人物']);
    expect((await notes.revisions(one.id)).single['body'], one.body);
    expect(await notes.readEditDraft(current), isEmpty);
    expect(await notes.readEditDraft(two), other);
    expect(await notes.draft('reply:${one.id}'), '追问原样');
    expect(await _count(store, 'idea_runs'), 0);
    expect(await _count(store, 'ai_usage_attempts'), 0);
  });

  test('a real SQL failure deleting draft rolls back canonical update and old revision', () async {
    final encoded = _draft(one).encode();
    await notes.saveEditDraft(one, encoded);
    await store.customStatement(
      '''CREATE TRIGGER reject_edit_draft_clear BEFORE DELETE ON idea_drafts
      WHEN OLD.name='edit:${one.id}' BEGIN SELECT RAISE(ABORT,'synthetic clear failure'); END''',
    );
    await expectLater(
      notes.saveEditedIdea(one, title: '不能半保存', body: '不能半保存', tags: []),
      throwsA(anything),
    );
    expect((await notes.byId(one.id))!.snapshot(), one.snapshot());
    expect(await notes.revisions(one.id), isEmpty);
    expect(await notes.readEditDraft(one), encoded);
  });

  test('a stale canonical revision blocks commit without losing draft; explicit latest owner can commit', () async {
    await notes.edit(one.id, title: '另一个窗口', body: '外部已保存', tags: []);
    final encoded = _draft(one).encode();
    await notes.saveEditDraft(one, encoded);
    await expectLater(
      notes.saveEditedIdea(one, title: '旧窗口', body: '旧输入', tags: []),
      throwsStateError,
    );
    expect(await notes.readEditDraft(one), encoded);
    expect((await notes.byId(one.id))!.body, '外部已保存');
    final latest = (await notes.byId(one.id))!;
    await notes.saveEditedIdea(
      latest,
      title: '明确核对后的保存',
      body: '合并后',
      tags: [],
    );
    expect(await notes.readEditDraft((await notes.byId(one.id))!), isEmpty);
    expect(await notes.revisions(one.id), hasLength(2));
  });

  test('shared queue orders different repository wrappers; another note is not blocked', () async {
    final release = Completer<void>();
    final held = DraftIoQueue.run(
      store,
      'idea-edit:${one.id}',
      () => release.future,
    );
    final encoded = _draft(one).encode();
    final write = notes.saveEditDraft(one, encoded);
    var loaded = false;
    final read = IdeaRepository(store).readEditDraft(one).then((value) {
      loaded = true;
      return value;
    });
    final two = await notes.add(book, '独立点子', []);
    await notes.saveEditDraft(two, _draft(two).encode());
    expect(loaded, isFalse);
    release.complete();
    await held;
    await write;
    expect(await read, encoded);
  });

  test(
    'late autosave after actual owner purge cannot recreate an orphan draft',
    () async {
      final encoded = _draft(one).encode();
      await notes.saveEditDraft(one, encoded);
      final release = Completer<void>(), entered = Completer<void>();
      final purgeReady = Completer<void>();
      final held = DraftIoQueue.run(store, 'idea-edit:${one.id}', () {
        entered.complete();
        return release.future;
      });
      Future<void>? queued, purge;
      var queuedFinished = false, purgeFinished = false;
      Object? queuedError, purgeError;
      try {
        await entered.future;
        queued = notes
            .saveEditDraft(one, encoded)
            .then<void>(
              (_) => queuedFinished = true,
              onError: (Object error) => queuedError = error,
            );
        final shelf = ShelfRepository(
          store,
          root,
          beforePurge: () async => purgeReady.complete(),
        );
        await shelf.trash(book, true);
        purge = shelf
            .purge(book)
            .then<void>(
              (_) => purgeFinished = true,
              onError: (Object error) => purgeError = error,
            );
        await purgeReady.future;
        // The pending write was queued before deletion. Purge must wait for
        // it rather than invalidate its owner while it is still held.
        expect(await notes.byId(one.id), isNotNull);
        expect(await notes.draft('edit:${one.id}'), encoded);
        expect(queuedFinished, false);
        expect(purgeFinished, false);
        release.complete();
        await held;
        await queued;
        await purge;
        expect(queuedError, isNull);
        expect(purgeError, isNull);
        expect(queuedFinished, true);
        expect(purgeFinished, true);
        expect(await notes.draft('edit:${one.id}'), isEmpty);
        // A genuinely late save starts after the owner was deleted. It still
        // fails closed and cannot recreate a personal draft for that old ID.
        await expectLater(notes.saveEditDraft(one, encoded), throwsStateError);
        expect(await _count(store, 'idea_drafts'), 0);
        expect(await notes.byId(one.id), isNull);
      } finally {
        if (!release.isCompleted) {
          release.complete();
        }
        await held;
        await queued;
        await purge;
      }
    },
  );

  test(
    'old readers, deleters and writers cannot act on a reused numeric note ID',
    () async {
      await store.customStatement('DELETE FROM ideas WHERE id=?', [one.id]);
      await store.customStatement(
        '''INSERT INTO ideas(id,book_id,body,tags,created,excerpt,title)
      VALUES(?,?,?,'[]',?,'','')''',
        [one.id, book, '复用编号的新点子', 'new-owner-created'],
      );
      final replacement = (await notes.byId(one.id))!;
      final encoded = _draft(replacement).encode();
      await notes.saveEditDraft(replacement, encoded);
      await expectLater(notes.readEditDraft(one), throwsStateError);
      await expectLater(notes.deleteEditDraft(one), throwsStateError);
      await expectLater(
        notes.saveEditDraft(one, _draft(one).encode()),
        throwsStateError,
      );
      await expectLater(
        notes.saveEditedIdea(one, title: '', body: '旧窗口覆盖', tags: []),
        throwsStateError,
      );
      expect(await notes.readEditDraft(replacement), encoded);
      expect((await notes.byId(one.id))!.body, replacement.body);
    },
  );

  test('soft archived owner keeps personal drafts and permits autosave, but blocks canonical commit', () async {
    await notes.archive(one.id, true);
    final encoded = _draft(one).encode();
    await notes.saveEditDraft(one, encoded);
    await expectLater(
      notes.saveEditedIdea(one, title: '', body: '误保存', tags: []),
      throwsStateError,
    );
    expect(await notes.readEditDraft(one), encoded);
    await notes.archive(one.id, false);
    await notes.saveEditedIdea(
      (await notes.byId(one.id))!,
      title: '',
      body: '恢复后保存',
      tags: [],
    );
    expect(await notes.draft('edit:${one.id}'), isEmpty);
  });

  test(
    'normal FileDB close drains an autosave not yet dispatched to SQLite',
    () async {
      final release = Completer<void>();
      final held = DraftIoQueue.run(
        store,
        'idea-edit:${one.id}',
        () => release.future,
      );
      final encoded = _draft(one, body: '最后一次键入🦊').encode();
      final pending = notes.saveEditDraft(one, encoded);
      var closed = false;
      final closing = store.close().then((_) => closed = true);
      await Future<void>.delayed(Duration.zero);
      expect(closed, isFalse);
      release.complete();
      await held;
      await pending;
      await closing;
      store = ReaderStore(File(p.join(root.path, 'reader.sqlite')));
      notes = IdeaRepository(store);
      expect(await notes.readEditDraft((await notes.byId(one.id))!), encoded);
      expect((await notes.byId(one.id))!.body, one.body);
    },
  );

  test('full backup restores typed draft, stale baseline and exact saved context without committing', () async {
    final origin = await _origin(store, book);
    final attachment = IdeaAttachment.ai(
      origin,
      '个人保留摘录',
      filterVersion: (await store.filterPolicy(book)).version,
    );
    final context = IdeaRevisionContext(
      (explanationId: origin.id, excerpt: '旧解释摘录'),
      [attachment],
    );
    final encoded = _draft(one, context: context).encode();
    await notes.saveEditDraft(one, encoded);
    await notes.edit(one.id, title: '更新正式标题', body: '更新正式正文', tags: []);
    final backup = LibraryBackup(store, root, root);
    final preview = await backup.inspect(
      await backup.create(Directory(p.join(root.path, 'backup'))),
    );
    final restored = ReaderStore(
      File(p.join(preview.directory, 'reader.sqlite')),
    );
    try {
      final repository = IdeaRepository(restored),
          owner = (await IdeaRepository(restored).byId(one.id))!;
      expect(await repository.readEditDraft(owner), encoded);
      expect(owner.body, '更新正式正文');
      expect((await repository.revisions(one.id)).single['body'], one.body);
      expect(await _count(restored, 'ai_explanations'), 1);
      expect(await _count(restored, 'idea_runs'), 0);
      expect(await _count(restored, 'ai_usage_attempts'), 0);
      expect(
        await restored.customSelect('PRAGMA foreign_key_check').get(),
        isEmpty,
      );
    } finally {
      await restored.close();
    }
  });

  test('draft UTF8 payload is attributed once to its owning book and follows trash scope', () async {
    final other = await _seed(store, root, 'other');
    final usage = LibraryContentUsageReader(store);
    final before = await usage.book(book),
        unrelatedBefore = await usage.book(other);
    final encoded = _draft(one).encode(), name = 'edit:${one.id}';
    await notes.saveEditDraft(one, encoded);
    final delta = utf8.encode(name).length + utf8.encode(encoded).length;
    expect((await usage.book(book))['灵感与历史']! - before['灵感与历史']!, delta);
    expect(await usage.book(other), unrelatedBefore);
    final current = await usage.all();
    await ShelfRepository(store, root).trash(book, true);
    final trashed = await usage.all();
    expect(
      trashed.categories['灵感与历史']!['回收站']! -
          current.categories['灵感与历史']!['回收站']!,
      greaterThanOrEqualTo(delta),
    );
    expect(await notes.readEditDraft(one), encoded);
  });

  test('generated cleanup counts retained edit context and preserves every draft byte', () async {
    final origin = await _origin(store, book);
    final attachment = IdeaAttachment.ai(
      origin,
      '个人保留摘录',
      filterVersion: (await store.filterPolicy(book)).version,
    );
    final encoded = _draft(
      one,
      context: IdeaRevisionContext(
        (explanationId: origin.id, excerpt: '保留解释'),
        [attachment],
      ),
    ).encode();
    await notes.saveEditDraft(one, encoded);
    final cleanup = GeneratedCleanup(store);
    final preview = await CleanupReferenceScanner(cleanup)
        .scan([await cleanup.inspect(book, 'explanation', origin.id)]);
    expect(preview.references['drafts'], 1);
    expect(
      preview.retainedUserBytes,
      greaterThanOrEqualTo(utf8.encode(encoded).length),
    );
    await GeneratedCleanupCommitter(
      cleanup,
      available: () => true,
    ).commit(preview);
    expect((await AiRepository(store).byId(origin.id))!.content, isEmpty);
    expect(await notes.readEditDraft(one), encoded);
    expect((await notes.byId(one.id))!.body, one.body);
  });

  test('old source cleanup counts and retains editor snapshot; later writes invalidate review', () async {
    final original = IdeaAttachment.original(
      await store.selection(book, 0, 6),
      filterVersion: (await store.filterPolicy(book)).version,
    );
    final encoded = _draft(
      one,
      context: IdeaRevisionContext(
        (explanationId: null, excerpt: ''),
        [original],
      ),
    ).encode();
    await notes.saveEditDraft(one, encoded);
    final next = await _seed(store, root, 'new-version', '新增序言。$_text');
    final versions = SourceVersions(
      store,
      Directory(p.join(root.path, 'originals')),
    );
    await versions.publish(await versions.prepare(book), next);
    final cleanup = SourceCleanup(store, root);
    final stale = await cleanup.inspect(book);
    expect(stale.references['drafts'], 1);
    final latest = _draft(
      one,
      body: '后续键入',
      context: IdeaEditDraft.decode(encoded, bookId: book)!.context,
    ).encode();
    await notes.saveEditDraft(one, latest);
    await expectLater(cleanup.commit(stale), throwsStateError);
    await cleanup.commit(await cleanup.inspect(book));
    expect(await store.sourceRemoved(book), isTrue);
    await expectLater(store.selection(book, 0, 6), throwsStateError);
    await notes.saveEditDraft(one, encoded);
    expect(await notes.readEditDraft(one), encoded);
    final backup = LibraryBackup(store, root, root);
    final preview = await backup.inspect(
      await backup.create(Directory(p.join(root.path, 'removed-backup'))),
    );
    final restored = ReaderStore(
      File(p.join(preview.directory, 'reader.sqlite')),
    );
    try {
      expect(await restored.sourceRemoved(book), isTrue);
      expect(
        await IdeaRepository(restored)
            .readEditDraft((await IdeaRepository(restored).byId(one.id))!),
        encoded,
      );
    } finally {
      await restored.close();
    }
    // The pruned family is then copied through the real selective service. Its
    // old source must stay absent while the draft's typed context is remapped.
    final service = SelectiveRestore(store, root, root);
    final review = await service.review(preview, [
      RestoreDecision(
        familyId: (await store.bookVersion(next)).familyId,
        action: RestoreAction.copy,
      ),
    ]);
    expect(review.blockers, isEmpty);
    expect(review.selectedBooks, 2);
    final merged = await service.prepare(preview, review);
    final copied = ReaderStore(File(p.join(merged.directory, 'reader.sqlite')));
    try {
      final row = await copied
          .customSelect(
            'SELECT i.id,i.book_id FROM ideas i WHERE i.id<>?',
            variables: [Variable(one.id)],
          )
          .getSingle();
      final mappedNote = (await IdeaRepository(copied)
          .byId(row.read<int>('id')))!;
      final mappedBook = row.read<int>('book_id');
      expect(mappedBook, isNot(book));
      expect(await copied.sourceRemoved(mappedBook), isTrue);
      final mapped = IdeaEditDraft.decode(
        await IdeaRepository(copied).readEditDraft(mappedNote),
        bookId: mappedBook,
      )!;
      expect(mapped.body, _draft(one).body);
      expect(mapped.context.attachments.single.toJson(), {
        ...original.toJson(),
        'book': mappedBook,
      });
      final originalPath =
          (await copied
                  .customSelect(
                    'SELECT path FROM books WHERE id=?',
                    variables: [Variable(mappedBook)],
                  )
                  .getSingle())
              .read<String>('path');
      expect(await File(originalPath).exists(), isFalse);
      expect(await notes.readEditDraft(one), encoded);
    } finally {
      await copied.close();
    }
  });

  for (final invalid in [
    'format',
    'baseCreated',
    'orphan',
    'contextOwner',
    'oversize',
    'badName',
  ]) {
    test('backup refuses invalid typed edit draft: $invalid', () async {
      final raw = _draft(one).toJson();
      var name = 'edit:${one.id}';
      switch (invalid) {
        case 'format':
          raw['format'] = 'unknown-format';
        case 'baseCreated':
          raw['baseCreated'] = 'other-owner';
        case 'orphan':
          name = 'edit:999999';
        case 'badName':
          name = 'edit:01';
        case 'contextOwner':
          final attachment = IdeaAttachment.original(
            await store.selection(book, 0, 6),
          );
          final json = attachment.toJson()..['book'] = book + 100;
          (raw['context'] as Map)['attachments'] = [json];
        case 'oversize':
          raw['body'] = '大' * 210000;
      }
      await notes.saveDraft(name, jsonEncode(raw));
      await expectLater(
        LibraryBackup(
          store,
          root,
          root,
        ).create(Directory(p.join(root.path, 'invalid-$invalid'))),
        throwsA(isA<FormatException>()),
      );
      expect((await notes.byId(one.id))!.snapshot(), one.snapshot());
      expect(
        await Directory(p.join(root.path, 'library-activations')).exists(),
        isFalse,
      );
    });
  }

  test('selective review exposes an actual external explanation reference in a typed draft', () async {
    final incomingRoot = await Directory(
      p.join(root.path, 'dependency-incoming'),
    ).create();
    final incoming = ReaderStore(
      File(p.join(incomingRoot.path, 'reader.sqlite')),
    );
    try {
      final ownerBook = await _seed(incoming, incomingRoot, 'owner');
      final referenceBook = await _seed(incoming, incomingRoot, 'reference');
      final origin = await _origin(incoming, referenceBook);
      final owner = await IdeaRepository(incoming)
          .add(ownerBook, '拥有草稿的点子', []);
      final encoded = _draft(
        owner,
        context: IdeaRevisionContext((
          explanationId: origin.id,
          excerpt: '尚未核对的历史摘录',
        ), const []),
      ).encode();
      // Personal drafts deliberately preserve temporarily invalid provenance;
      // explicit canonical save still validates it. Selective review must see
      // this edge rather than silently aliasing it to a local numeric ID.
      await IdeaRepository(incoming).saveEditDraft(owner, encoded);
      final backup = LibraryBackup(incoming, incomingRoot, incomingRoot);
      final checked = await LibraryBackup(store, root, root).inspect(
        await backup.create(Directory(p.join(incomingRoot.path, 'export'))),
      );
      final service = SelectiveRestore(store, root, root);
      final choice = RestoreDecision(
        familyId: (await incoming.bookVersion(ownerBook)).familyId,
        action: RestoreAction.copy,
      );
      final incomplete = await service.review(checked, [choice]);
      expect(incomplete.blockers, isNotEmpty);
      expect(
        incomplete.blockers.join('\n'),
        contains('未选择的 伴读解释 #${origin.id}'),
      );
      await expectLater(
        service.prepare(checked, incomplete),
        throwsFormatException,
      );
      final complete = await service.review(checked, [
        choice,
        RestoreDecision(
          familyId: (await incoming.bookVersion(referenceBook)).familyId,
          action: RestoreAction.copy,
        ),
      ]);
      expect(complete.blockers, isEmpty);
      expect(complete.selectedFamilies, 2);
      final merged = await service.prepare(checked, complete);
      final restored = ReaderStore(
        File(p.join(merged.directory, 'reader.sqlite')),
      );
      try {
        final row = await restored
            .customSelect("SELECT id FROM ideas WHERE body='拥有草稿的点子'")
            .getSingle();
        final mappedOwner = (await IdeaRepository(restored)
            .byId(row.read<int>('id')))!;
        final value = IdeaEditDraft.decode(
          await IdeaRepository(restored).readEditDraft(mappedOwner),
          bookId: mappedOwner.bookId,
        )!;
        expect(value.body, _draft(owner).body);
        final mappedOrigin = (await AiRepository(restored)
            .byId(value.context.legacy.explanationId!))!;
        expect(mappedOrigin.source.bookId, isNot(mappedOwner.bookId));
        expect(mappedOrigin.source.text, origin.source.text);
      } finally {
        await restored.close();
      }
    } finally {
      await incoming.close();
    }
  });

  test('selective copy reserves a fresh identity for a missing historical explanation in edit draft', () async {
    final localOrigin = await _origin(store, book);
    final incomingRoot = await Directory(p.join(root.path, 'missing-incoming'))
        .create();
    final incoming = ReaderStore(
      File(p.join(incomingRoot.path, 'reader.sqlite')),
    );
    try {
      final importedBook = await _seed(incoming, incomingRoot, 'missing');
      final owner = await IdeaRepository(incoming)
          .add(importedBook, '只有历史解释编号', []);
      final encoded = _draft(
        owner,
        context: IdeaRevisionContext((
          explanationId: localOrigin.id,
          excerpt: '已不存在解释的个人摘录',
        ), const []),
      ).encode();
      await IdeaRepository(incoming).saveEditDraft(owner, encoded);
      expect(await _count(incoming, 'ai_explanations'), 0);
      final backup = LibraryBackup(incoming, incomingRoot, incomingRoot);
      final checked = await LibraryBackup(store, root, root).inspect(
        await backup.create(Directory(p.join(incomingRoot.path, 'export'))),
      );
      final service = SelectiveRestore(store, root, root);
      final review = await service.review(checked, [
        RestoreDecision(
          familyId: (await incoming.bookVersion(importedBook)).familyId,
          action: RestoreAction.copy,
        ),
      ]);
      expect(review.blockers, isEmpty);
      final merged = await service.prepare(checked, review);
      final restored = ReaderStore(
        File(p.join(merged.directory, 'reader.sqlite')),
      );
      try {
        final row = await restored
            .customSelect("SELECT id FROM ideas WHERE body='只有历史解释编号'")
            .getSingle();
        final mappedOwner = (await IdeaRepository(restored)
            .byId(row.read<int>('id')))!;
        final value = IdeaEditDraft.decode(
          await IdeaRepository(restored).readEditDraft(mappedOwner),
          bookId: mappedOwner.bookId,
        )!;
        expect(value.context.legacy.explanationId, isNot(localOrigin.id));
        expect(
          await AiRepository(restored)
              .byId(value.context.legacy.explanationId!),
          isNull,
        );
        expect(
          (await AiRepository(restored).byId(localOrigin.id))!.content,
          localOrigin.content,
        );
        expect(value.context.legacy.excerpt, '已不存在解释的个人摘录');
      } finally {
        await restored.close();
      }
    } finally {
      await incoming.close();
    }
  });

  for (final action in RestoreAction.values) {
    test(
      'selective ${action.name} maps typed ownership and embedded context without rewriting personal text',
      () async {
        final incomingRoot = await Directory(p.join(root.path, 'incoming'))
            .create();
        final incoming = ReaderStore(
          File(p.join(incomingRoot.path, 'reader.sqlite')),
        );
        try {
          final importedBook = await _seed(incoming, incomingRoot, 'source');
          final importedNotes = IdeaRepository(incoming);
          final imported = await importedNotes.add(importedBook, '备份正式点子', []);
          final origin = await _origin(incoming, importedBook);
          final attachment = IdeaAttachment.ai(
            origin,
            '来源快照 #1',
            filterVersion: 'frozen-filter-v1',
          );
          final encoded = _draft(
            imported,
            context: IdeaRevisionContext(
              (explanationId: origin.id, excerpt: '历史解释'),
              [attachment],
            ),
          ).encode();
          await importedNotes.saveEditDraft(imported, encoded);
          final localEncoded = _draft(one, body: '本机未保存输入').encode();
          await notes.saveEditDraft(one, localEncoded);
          final retainedBook = await _seed(store, root, 'retained');
          final retained = await notes.add(retainedBook, '不被替换的正式点子', []);
          final retainedEncoded = _draft(retained, body: '不被替换的草稿').encode();
          await notes.saveEditDraft(retained, retainedEncoded);
          final extraBook = await _seed(incoming, incomingRoot, 'extra');
          final backup = LibraryBackup(incoming, incomingRoot, incomingRoot);
          final archive = await backup.create(
            Directory(p.join(incomingRoot.path, 'export')),
          );
          final checked = await LibraryBackup(
            store,
            root,
            root,
          ).inspect(archive);
          final service = SelectiveRestore(store, root, root);
          final choices = [
            RestoreDecision(
              familyId: (await incoming.bookVersion(importedBook)).familyId,
              action: action,
              targetFamilyId: action == RestoreAction.replace
                  ? (await store.bookVersion(book)).familyId
                  : null,
            ),
            RestoreDecision(
              familyId: (await incoming.bookVersion(extraBook)).familyId,
              action: action == RestoreAction.skip
                  ? RestoreAction.copy
                  : RestoreAction.skip,
            ),
          ];
          final review = await service.review(checked, choices);
          expect(review.blockers, isEmpty);
          final result = await service.prepare(checked, review);
          final restored = ReaderStore(
            File(p.join(result.directory, 'reader.sqlite')),
          );
          try {
            final repository = IdeaRepository(restored);
            expect(
              await repository.readEditDraft(
                (await repository.byId(retained.id))!,
              ),
              retainedEncoded,
            );
            final rows = await restored
                .customSelect(
                  "SELECT id,book_id FROM ideas WHERE body='备份正式点子'",
                )
                .get();
            if (action == RestoreAction.skip) {
              expect(rows, isEmpty);
              expect(
                await repository.readEditDraft(
                  (await repository.byId(one.id))!,
                ),
                localEncoded,
              );
            } else {
              final newId = rows.single.read<int>('id'),
                  newBook = rows.single.read<int>('book_id');
              final owner = (await repository.byId(newId))!;
              final value = IdeaEditDraft.decode(
                await repository.readEditDraft(owner),
                bookId: newBook,
              )!;
              expect(newId, isNot(imported.id));
              expect(newBook, isNot(importedBook));
              expect(value.body, _draft(imported).body);
              expect(value.title, _draft(imported).title);
              expect(value.rawTags, _draft(imported).rawTags);
              expect(value.baseCreated, imported.created);
              expect(value.baseUpdated, imported.updated);
              expect(value.context.attachments.single.toJson(), {
                ...attachment.toJson(),
                'book': newBook,
                'explanation': value.context.legacy.explanationId,
              });
              final explanation = await AiRepository(restored)
                  .byId(value.context.legacy.explanationId!);
              expect(explanation!.source.bookId, newBook);
              expect(explanation.source.start, origin.source.start);
              expect(explanation.source.end, origin.source.end);
              if (action == RestoreAction.copy) {
                expect(
                  await repository.readEditDraft(
                    (await repository.byId(one.id))!,
                  ),
                  localEncoded,
                );
              } else {
                expect(await repository.byId(one.id), isNull);
                expect(await repository.draft('edit:${one.id}'), isEmpty);
              }
            }
            expect(
              await restored.customSelect('PRAGMA foreign_key_check').get(),
              isEmpty,
            );
            expect(await _count(restored, 'idea_runs'), 0);
            expect(await _count(restored, 'ai_usage_attempts'), 0);
          } finally {
            await restored.close();
          }
          expect(await notes.readEditDraft(one), localEncoded);
        } finally {
          await incoming.close();
        }
      },
    );
  }
}
