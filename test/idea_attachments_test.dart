import 'dart:convert';
import 'dart:io';

import 'helpers/legacy_schema.dart';

import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/core/read_scope.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/core/text_filter_policy.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/schema_version.dart';
import 'package:bandu_reader/ideas/attachment.dart';
import 'package:bandu_reader/ideas/attachment_access.dart';
import 'package:bandu_reader/ideas/repository.dart';
import 'package:bandu_reader/ideas/session.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart';

import 'ai_repository_test.dart' show MemoryVault;
import 'conversation_test.dart' show ImmediateRequest;

void main() {
  group('bounded idea attachments', () {
    late ReaderStore store;
    late IdeaRepository notes;
    late AiRepository ai;
    late int book, other;
    late List<List<Map<String, String>>> sent;
    late IdeaSession session;
    var allowed = true;
    const profile = ApiProfile(
      id: 'one',
      name: '离线测试',
      baseUrl: 'https://example.com',
      model: 'synthetic',
      isDefault: true,
    );
    setUp(() async {
      store = ReaderStore.forTest(NativeDatabase.memory());
      notes = IdeaRepository(store);
      ai = AiRepository(store);
      book = await store.addBook('第一本', 'synthetic-one.txt');
      other = await store.addBook('第二本', 'synthetic-two.txt');
      for (final id in [book, other]) {
        await store.addBlocks(id, [const TextBlock(0, 0, 'ABCDEFGHIJKLMNO')]);
        await store.setState(id, 'ready');
      }
      await ai.saveProfile(profile);
      await ai.saveSettings(book, const CompanionSettings(profileId: 'one'));
      sent = [];
      allowed = true;
      session = IdeaSession(
        notes,
        ai,
        MemoryVault()..values['one'] = 'synthetic-only',
        checkSource: (_, _) async {
          if (!allowed) throw StateError('范围已收紧');
        },
        scopeRevision: () => 0,
        available: () => true,
        requestFactory: () => ImmediateRequest(sent.add),
      );
    });
    tearDown(() async {
      session.dispose();
      await store.close();
    });
    Future<IdeaAttachment> original([int start = 0, int end = 5]) async =>
        IdeaAttachment.original(
          await store.selection(book, start, end),
          filterVersion: (await store.filterPolicy(book)).version,
        );

    test('removing context preserves its previous version, original text and generated discussion', () async {
      final item = await original();
      final note = await notes.add(book, '原始想法', [], attachments: [item]);
      await session.discuss(note);
      final run = session.current!;
      expect(run.status, 'complete');
      expect(sent.single[1]['content'], contains('ABCDE'));
      await notes.edit(
        note.id,
        title: '',
        body: note.body,
        tags: [],
        attachments: [],
      );
      final updated = (await notes.byId(note.id))!;
      expect(updated.attachments, isEmpty);
      final revision = (await notes.revisions(note.id)).single;
      final context = jsonDecode(revision['context']! as String) as Map;
      expect(
        (context['attachments'] as List).single['sourceHash'],
        item.sourceHash,
      );
      expect(
        jsonDecode(
          (await notes.run(run.id))!.snapshot,
        )['notes'][0]['attachments'][0]['text'],
        'ABCDE',
      );
      expect(ideaRunUsesCurrentNote(run, updated), false);
      expect((await store.selection(book, 0, 15)).text, 'ABCDEFGHIJKLMNO');
    });

    test(
      'legacy snapshots keep their old shape when no new context is attached',
      () async {
        final note = await notes.add(book, '旧式点子', []);
        expect(note.snapshot().containsKey('attachments'), false);
        expect(note.attachments, isEmpty);
        expect((await store.usageTotals()).attempts, 0);
      },
    );

    test('cross-book, forged text and changed canonical hashes are rejected before saving', () async {
      final item = await original();
      await expectLater(
        notes.add(other, '串书', [], attachments: [item]),
        throwsStateError,
      );
      for (final edit in [
        {'text': '伪造原文'},
        {'sourceHash': 'a' * 64},
      ]) {
        final changed = IdeaAttachment.fromJson({...item.toJson(), ...edit});
        await expectLater(
          notes.add(book, '错误引用', [], attachments: [changed]),
          throwsStateError,
        );
      }
      expect(await notes.list(bookId: book), isEmpty);
    });

    test(
      'attachment count, unique identity and aggregate text have hard limits',
      () async {
        final item = await original();
        expect(
          () => IdeaAttachment.decode([item.toJson(), item.toJson()]),
          throwsStateError,
        );
        expect(
          () => IdeaAttachment.decode(
            List.generate(
              9,
              (_) => {...item.toJson(), 'key': IdeaAttachment.newKey()},
            ),
          ),
          throwsStateError,
        );
        expect(
          () => IdeaAttachment.decode(
            List.generate(
              4,
              (i) => {
                ...item.toJson(),
                'key': IdeaAttachment.newKey(),
                'text': '文' * (i == 3 ? 1 : 8000),
              },
            ),
          ),
          throwsStateError,
        );
      },
    );

    test('a filtered old original context blocks new paid work without losing the note', () async {
      final item = await original();
      final note = await notes.add(book, '自己的想法', [], attachments: [item]);
      await store.saveTextFilters(book, [const TextFilterRule('BC')]);
      await expectLater(session.discuss(note), throwsStateError);
      expect(sent, isEmpty);
      expect(session.error, contains('过滤规则已变化'));
      expect((await notes.byId(note.id))!.body, note.body);
      expect((await store.usageTotals()).attempts, 0);
    });

    test('original attachment permission is checked before dispatch', () async {
      final note = await notes.add(
        book,
        '自己的想法',
        [],
        attachments: [await original()],
      );
      allowed = false;
      await expectLater(session.discuss(note), throwsStateError);
      expect(sent, isEmpty);
      expect(session.error, contains('范围已收紧'));
      expect((await store.usageTotals()).attempts, 0);
    });

    test('AI context remains a separate interpretation and non-strict history cannot enter a strict task', () async {
      final source = await store.selection(book, 0, 5);
      final origin = await ai.create(
        source,
        profile,
        const CompanionSettings(profileId: 'one', strict: false),
      );
      final completed = origin.update(content: '这可能是一种隐喻。', status: 'complete');
      await ai.save(completed);
      final item = IdeaAttachment.ai(
        completed,
        '可能是一种隐喻',
        filterVersion: (await store.filterPolicy(book)).version,
      );
      final note = await notes.add(book, '我有个猜想', [], attachments: [item]);
      await expectLater(session.discuss(note), throwsStateError);
      expect(sent, isEmpty);
      expect(session.error, contains('非严格模式'));
      expect((await notes.byId(note.id))!.attachments.single.kind, 'ai');
    });

    test(
      'restoring a blank legacy context actually clears the previous reference',
      () async {
        final origin = await ai.create(
          await store.selection(book, 0, 5),
          profile,
          const CompanionSettings(profileId: 'one'),
        );
        final note = await notes.add(
          book,
          '旧片段',
          [],
          explanationId: origin.id,
          excerpt: '解释内容',
        );
        await notes.edit(
          note.id,
          title: '',
          body: note.body,
          tags: [],
          legacyContext: (explanationId: null, excerpt: ''),
        );
        final current = (await notes.byId(note.id))!;
        expect(current.explanationId, isNull);
        expect(current.excerpt, isEmpty);
        expect(
          jsonDecode(
            (await notes.revisions(note.id)).single['context']! as String,
          )['explanation'],
          origin.id,
        );
      },
    );

    test(
      'only the live checker can grant visible-page access beyond a bookmark',
      () async {
        final visible = await store.selection(book, 0, 4),
            later = await store.selection(book, 8, 12);
        await store.markRead(book, [const SourceRange(0, 15)]);
        Future<void> live(SourceSelection source, CompanionSettings _) async {
          if (source.bookId != book || source.end > 4) {
            throw StateError('不在真实视口中');
          }
        }

        await checkIdeaSourceAcrossBooks(
          store,
          visible,
          const CompanionSettings(),
          liveCheck: live,
        );
        await expectLater(
          checkIdeaSourceAcrossBooks(
            store,
            later,
            const CompanionSettings(),
            liveCheck: live,
          ),
          throwsStateError,
        );
        await expectLater(
          checkDetachedIdeaSource(store, visible, const CompanionSettings()),
          throwsStateError,
        );
      },
    );

    test('closed-book strict access obeys its bookmark, even with continuous old reading evidence', () async {
      final early = await store.selection(book, 0, 4),
          later = await store.selection(book, 8, 12);
      const strict = CompanionSettings();
      await expectLater(
        checkDetachedIdeaSource(store, early, strict),
        throwsStateError,
      );
      await store.markRead(book, [
        const SourceRange(0, 4),
        const SourceRange(8, 12),
      ]);
      await store.saveReadingState(book, const ReadingState(offset: 4));
      await checkDetachedIdeaSource(store, early, strict);
      await expectLater(
        checkDetachedIdeaSource(store, later, strict),
        throwsStateError,
      );
      await checkDetachedIdeaSource(
        store,
        later,
        const CompanionSettings(historicalRead: true),
      );
      await store.saveReadingState(book, const ReadingState(offset: 10));
      await expectLater(
        checkDetachedIdeaSource(store, later, strict),
        throwsStateError,
      );
      await store.saveReadingState(book, const ReadingState(offset: 12));
      await checkDetachedIdeaSource(store, later, strict);
      await store.saveReadingState(book, const ReadingState(offset: 0));
      await expectLater(
        checkDetachedIdeaSource(store, later, strict),
        throwsStateError,
      );
      await store.markRead(book, [const SourceRange(0, 15)]);
      await expectLater(
        checkDetachedIdeaSource(store, early, strict),
        throwsStateError,
      );
      await expectLater(
        checkDetachedIdeaSource(store, later, strict),
        throwsStateError,
      );
    });
  });

  test('schema 28 upgrade preserves legacy notes and adds empty bounded-context columns', () async {
    final root = await Directory.systemTemp.createTemp('bandu-idea-v29-');
    final path = '${root.path}/reader.sqlite';
    var store = ReaderStore(File(path));
    try {
      final id = await store.addBook('旧书库', 'old.txt');
      await store.addBlocks(id, [const TextBlock(0, 0, '旧原文')]);
      final note = await IdeaRepository(store).add(id, '旧点子', ['旧标签']);
      await store.close();
      final old = sqlite3.open(path);
      try {
        removeFutureFixtureTables(old, 28);
        old.execute('ALTER TABLE ideas DROP COLUMN attachments');
        old.execute('ALTER TABLE idea_revisions DROP COLUMN context');
        old.execute('PRAGMA user_version=28');
      } finally {
        old.close();
      }
      store = ReaderStore(File(path));
      final restored = (await IdeaRepository(store).byId(note.id))!;
      expect(store.schemaVersion, readerSchemaVersion);
      expect(restored.body, '旧点子');
      expect(restored.tags, ['旧标签']);
      expect(restored.attachments, isEmpty);
      expect(restored.snapshot().containsKey('attachments'), false);
      expect((await store.selection(id, 0, 3)).text, '旧原文');
    } finally {
      await store.close();
      if (root.parent.absolute.path != Directory.systemTemp.absolute.path ||
          !root.path.contains('bandu-idea-v29-')) {
        throw StateError('Unexpected fixture');
      }
      await root.delete(recursive: true);
    }
  });
}
