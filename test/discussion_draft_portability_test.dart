import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/library_backup.dart';
import 'package:bandu_reader/data/cleanup_references.dart';
import 'package:bandu_reader/data/generated_cleanup.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/restore_identity_map.dart';
import 'package:bandu_reader/data/selective_restore.dart';
import 'package:bandu_reader/ideas/discussion_draft.dart';
import 'package:bandu_reader/ideas/reply_identity.dart';
import 'package:bandu_reader/ideas/repository.dart';
import 'package:bandu_reader/ideas/session.dart';
import 'package:flutter_test/flutter_test.dart';

import 'ai_repository_test.dart' show MemoryVault;
import 'conversation_test.dart' show ImmediateRequest;
import 'helpers/corrupt_backup.dart';

void main() {
  test('legacy text stays opaque and structured null is an explicit fresh discussion', () {
    for (final text in [
      'plain draft',
      '{"id":3}',
      '{"format":"bandu-summary-reply-v1","text":"literal","parent":5}',
    ]) {
      final draft = DiscussionReplyDraft.decode(text);
      expect(draft.text, text);
      expect(draft.hasSelection, false);
      expect(draft.encode(), text);
    }
    final draft = DiscussionReplyDraft.decode(
      const DiscussionReplyDraft('new root', parentId: null).encode(),
    );
    expect(draft.hasSelection, true);
    expect(draft.parentId, isNull);
    expect(draft.text, 'new root');
    for (final parent in [0, -1, '5']) {
      expect(
        () => DiscussionReplyDraft.decode(
          jsonEncode({
            'format': 'bandu-idea-reply-v1',
            'text': 'kept',
            'parent': parent,
          }),
        ),
        throwsStateError,
      );
    }
    expect(
      () => DiscussionReplyDraft.decode(
        '{"format":"bandu-idea-reply-v1","text":"kept"}',
      ),
      throwsStateError,
    );
  });

  test('typed reply parent maps as an idea run while cross-domain literal JSON remains unchanged', () {
    final maps = RestoreIdentityMaps(
      ids: {
        'ideas': {1: 101},
        'books': {1: 101},
        'idea_runs': {5: 105},
        'idea_summary_edits': {9: 109},
      },
    );
    final body = const DiscussionReplyDraft(
      'literal parent 5 stays in text',
      parentId: 5,
    ).encode();
    final original = <String, Object?>{'name': 'reply:1', 'body': body};
    expect(
      RestoreRowCodec.references('idea_drafts', original),
      contains(const RestoreReference('idea_runs', 5)),
    );
    final mapped = RestoreRowCodec.rewrite('idea_drafts', original, maps);
    expect(mapped['name'], 'reply:101');
    final draft = DiscussionReplyDraft.decode(mapped['body'] as String);
    expect(draft.parentId, 105);
    expect(draft.text, 'literal parent 5 stays in text');
    expect(original['body'], body);
    for (final value in [
      {'name': 'summary:1', 'body': body},
    ]) {
      final result = RestoreRowCodec.rewrite('idea_drafts', value, maps);
      expect(result['body'], value['body']);
      expect(
        RestoreRowCodec.references(
          'idea_drafts',
          value,
        ).where((r) => r.domain == 'idea_runs'),
        isEmpty,
      );
    }
    // Older reserved summary tags already carried references in reply keys.
    // Retain that restore contract even though the UI displays legacy text.
    final reserved = RestoreRowCodec.rewrite('idea_drafts', {
      'name': 'reply:1',
      'body': '{"format":"bandu-summary-reply-v1","text":"literal","parent":5,"edit":9}',
    }, maps);
    expect(jsonDecode(reserved['body'] as String), {
      'format': 'bandu-summary-reply-v1',
      'text': 'literal',
      'parent': 105,
      'edit': 109,
    });
    final fresh = RestoreRowCodec.rewrite('idea_drafts', {
      'name': 'reply:1',
      'body': const DiscussionReplyDraft('root').encode(),
    }, maps);
    expect(
      DiscussionReplyDraft.decode(fresh['body'] as String).parentId,
      isNull,
    );
  });

  test('full and selective restore preserve explicit discussion branch with colliding local IDs and reject malformed typed archives', () async {
    final temp = await Directory.systemTemp.createTemp('bandu-reply-portable-');
    final localRoot = await Directory('${temp.path}/local').create();
    final incomingRoot = await Directory('${temp.path}/incoming').create();
    final local = ReaderStore(File('${localRoot.path}/reader.sqlite'));
    final incoming = ReaderStore(File('${incomingRoot.path}/reader.sqlite'));
    ReaderStore? restored;
    final sessions = <IdeaSession>[];
    try {
      Future<({int book, Idea note, IdeaRun run})> seed(
        ReaderStore store,
        Directory root,
        String text,
      ) async {
        final source = File('${root.path}/originals/source.txt');
        await source.parent.create();
        await source.writeAsString(text);
        final book = await store.addBook(text, source.path);
        await store.addBlocks(book, [TextBlock(0, 0, text)]);
        await store.setState(book, 'ready');
        final ai = AiRepository(store), notes = IdeaRepository(store);
        await ai.saveProfile(
          const ApiProfile(
            id: 'one',
            name: 'synthetic',
            baseUrl: 'https://example.invalid',
            model: 'offline',
            isDefault: true,
          ),
        );
        final note = await notes.add(book, text, []);
        final session = IdeaSession(
          notes,
          ai,
          MemoryVault()..values['one'] = 'synthetic-only',
          checkSource: (_, _) async {},
          scopeRevision: () => 0,
          available: () => true,
          requestFactory: () => ImmediateRequest((_) {}),
        );
        sessions.add(session);
        await session.discuss(note);
        final run = session.current!;
        await notes.saveDraft(
          'reply:${note.id}',
          DiscussionReplyDraft(
            '$text draft',
            parentId: run.id,
            identity: ReplyDraftIdentity(parentCreated: run.created),
          ).encode(),
        );
        return (book: book, note: note, run: run);
      }

      final existing = await seed(local, localRoot, 'local');
      final source = await seed(incoming, incomingRoot, 'incoming');
      final cleanup = GeneratedCleanup(incoming);
      final cleanupPreview = await CleanupReferenceScanner(
        cleanup,
      ).scan([await cleanup.inspect(source.book, 'idea_run', source.run.id)]);
      expect(cleanupPreview.references['drafts'], 1);
      final service = LibraryBackup(local, localRoot, localRoot);
      final archive = await LibraryBackup(
        incoming,
        incomingRoot,
        incomingRoot,
      ).create(Directory('${incomingRoot.path}/export'));
      final preview = await service.inspect(archive);
      final full = ReaderStore(File('${preview.directory}/reader.sqlite'));
      try {
        final draft = DiscussionReplyDraft.decode(
          await IdeaRepository(full).draft('reply:${source.note.id}'),
        );
        expect(draft.parentId, source.run.id);
        expect(draft.text, 'incoming draft');
        expect(draft.unavailable, false);
        expect(draft.identity.parentCreated, source.run.created);
      } finally {
        await full.close();
      }
      final selective = SelectiveRestore(local, localRoot, localRoot);
      final reviewed = await selective.review(preview, [
        RestoreDecision(
          familyId: (await incoming.bookVersion(source.book)).familyId,
          action: RestoreAction.copy,
        ),
      ]);
      expect(reviewed.canPrepare, true);
      final prepared = await selective.prepare(preview, reviewed);
      final merged = restored = ReaderStore(
        File('${prepared.directory}/reader.sqlite'),
      );
      final notes = await IdeaRepository(merged).list();
      final copied = notes.singleWhere((n) => n.body == 'incoming');
      final copiedDraft = DiscussionReplyDraft.decode(
        await IdeaRepository(merged).draft('reply:${copied.id}'),
      );
      final copiedParent = (await IdeaRepository(merged)
          .run(copiedDraft.parentId!))!;
      expect(copiedDraft.parentId, isNot(source.run.id));
      expect(copiedParent.ideaId, copied.id);
      expect(copiedParent.bookId, copied.bookId);
      expect(copiedDraft.text, 'incoming draft');
      expect(copiedDraft.unavailable, false);
      expect(copiedDraft.identity.parentCreated, copiedParent.created);
      expect(
        DiscussionReplyDraft.decode(
          await IdeaRepository(merged).draft('reply:${existing.note.id}'),
        ).parentId,
        existing.run.id,
      );
      expect((await activeLibrary(localRoot)).path, localRoot.path);
      expect((await local.usageTotals()).attempts, 1);
      final malformed = await corruptBackupDatabase(
        archive,
        Directory('${incomingRoot.path}/bad'),
        (db) {
          db.execute('UPDATE idea_drafts SET body=? WHERE name=?', [
            jsonEncode({
              'format': 'bandu-idea-reply-v1',
              'text': 'kept',
              'parent': -3,
            }),
            'reply:${source.note.id}',
          ]);
          db.execute('UPDATE idea_drafts SET rowid=-7');
        },
      );
      await expectLater(service.inspect(malformed), throwsFormatException);
    } finally {
      for (final session in sessions) {
        session.dispose();
      }
      await restored?.close();
      await local.close();
      await incoming.close();
      if (!temp.path
          .split(Platform.pathSeparator)
          .last
          .startsWith('bandu-reply-portable-')) {
        throw StateError('Unexpected fixture');
      }
      await temp.delete(recursive: true);
    }
  });
}
