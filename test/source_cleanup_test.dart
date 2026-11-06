import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/ai/session.dart';
import 'package:bandu_reader/core/read_scope.dart';
import 'package:bandu_reader/core/source_fingerprint.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/shelf_repository.dart';
import 'package:bandu_reader/data/source_cleanup.dart';
import 'package:bandu_reader/data/source_versions.dart';
import 'package:bandu_reader/ideas/attachment.dart';
import 'package:bandu_reader/ideas/repository.dart';
import 'package:bandu_reader/ideas/session.dart';
import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart' show Variable;
import 'package:flutter_test/flutter_test.dart';

import 'ai_repository_test.dart' show MemoryVault;
import 'conversation_test.dart' show DelayedVault, ImmediateRequest;

void main() {
  late Directory root, originals;
  late ReaderStore store;
  late SourceCleanup cleanup;
  late int old, current;
  late String oldPath, currentPath;
  const text = '银狐在桥边等候旅人。';
  const profile = ApiProfile(
    id: 'offline',
    name: '离线',
    baseUrl: 'https://example.invalid',
    model: 'synthetic',
  );
  setUp(() async {
    root = await Directory.systemTemp.createTemp('bandu-source-cleanup-');
    originals = await Directory('${root.path}/originals').create();
    store = ReaderStore(File('${root.path}/reader.sqlite'));
    cleanup = SourceCleanup(store, root);
    Future<int> book(String name, String body) async {
      final file = File('${originals.path}/$name.txt');
      await file.writeAsString(body);
      final id = await store.addBook(name, file.path);
      await store.addBlocks(id, [TextBlock(0, 0, body)]);
      await store.setState(id, 'ready');
      final bytes = utf8.encode(body);
      await store.saveOriginalFingerprint(
        id,
        '$name.txt',
        'txt',
        SourceFingerprint(sha256.convert(bytes).toString(), bytes.length),
      );
      return id;
    }

    old = await book('old', text);
    current = await book('current', '新序。$text');
    final versions = SourceVersions(store, originals);
    await versions.publish(await versions.prepare(old), current);
    oldPath = (await ShelfRepository(store, root).byId(old))!.book.path;
    currentPath = (await ShelfRepository(store, root).byId(current))!.book.path;
    await store.markRead(old, [SourceRange(0, text.length)]);
    await store.saveReadingState(old, ReadingState(offset: text.length));
    await store.saveQuote(await store.selection(old, 0, 5));
    await store.ensureRecallIndex(old);
  });
  tearDown(() async {
    await store.close();
    if (root.parent.absolute.path != Directory.systemTemp.absolute.path ||
        !root.uri.pathSegments
            .where((part) => part.isNotEmpty)
            .last
            .startsWith('bandu-source-cleanup-')) {
      throw StateError('Unexpected source cleanup fixture');
    }
    await root.delete(recursive: true);
  });

  Future<int> scalar(String sql, [List<Variable> variables = const []]) async =>
      (await store.customSelect(sql, variables: variables).getSingle())
          .read<int>('n');

  test(
    'removed original rejects cached non-strict history without text filters',
    () async {
      final ai = AiRepository(store);
      const settings = CompanionSettings(profileId: 'offline', strict: false);
      await ai.saveProfile(profile);
      await ai.saveSettings(old, settings);
      final source = await store.selection(old, 0, 5);
      final answer = (await ai.create(
        source,
        profile,
        settings,
      )).update(content: '保存的旧版解释', status: 'complete');
      await ai.save(answer);
      final sent = <List<Map<String, String>>>[];
      final vault = MemoryVault()..values[profile.id] = 'synthetic-key';
      final session = CompanionSession(
        ai,
        vault,
        requestFactory: () => ImmediateRequest(sent.add),
      );
      addTearDown(session.dispose);
      await cleanup.commit(await cleanup.inspect(old));
      await expectLater(ai.validateFilteredHistory(answer), throwsStateError);
      await expectLater(session.followUp(answer, '继续讨论'), throwsStateError);
      await expectLater(session.explain(source, settings), throwsStateError);
      expect(sent, isEmpty);
      expect((await ai.byId(answer.id))!.content, answer.content);
      expect(await scalar('SELECT count(*) n FROM ai_usage_attempts'), 0);
    },
  );

  for (final wholeBook in [false, true]) {
    test(
      'non-strict ${wholeBook ? 'book chat' : 'explanation'} rechecks removed source after key lookup without a scope callback',
      () async {
        final ai = AiRepository(store);
        const settings = CompanionSettings(profileId: 'offline', strict: false);
        await ai.saveProfile(profile);
        await ai.saveSettings(old, settings);
        final source = await store.selection(old, 0, 5);
        final vault = DelayedVault();
        final sent = <List<Map<String, String>>>[];
        final session = CompanionSession(
          ai,
          vault,
          requestFactory: () => ImmediateRequest(sent.add),
        );
        addTearDown(session.dispose);
        // Preflight fails before creating an explanation row. Attach the
        // expected error before releasing asynchronous key lookup.
        final rejected = expectLater(
          wholeBook
              ? session.chat(source, '讨论这段情节', settings)
              : session.explain(source, settings),
          throwsA(
            isA<StateError>().having(
              (error) => error.message,
              'message',
              contains('旧原文版本已手动清理'),
            ),
          ),
        );
        await vault.ready.future;
        await cleanup.commit(await cleanup.inspect(old));
        vault.release.complete('synthetic-key');
        await rejected;
        expect(sent, isEmpty);
        expect(session.current, isNull);
        expect(await ai.history(old), isEmpty);
        expect(await scalar('SELECT count(*) n FROM ai_usage_attempts'), 0);
        expect(await store.sourceRemoved(old), true);
      },
    );
  }

  for (final contextKind in ['original', 'ai', 'legacy']) {
    for (final duringKeyLookup in [false, true]) {
      test(
        'non-strict idea $contextKind context rejects a removed original ${duringKeyLookup ? 'after key lookup' : 'before key lookup'}',
        () async {
          final ai = AiRepository(store), notes = IdeaRepository(store);
          const settings = CompanionSettings(
            profileId: 'offline',
            strict: false,
          );
          await ai.saveProfile(profile);
          await ai.saveSettings(old, settings);
          final source = await store.selection(old, 0, 5);
          final answer = (await ai.create(
            source,
            profile,
            settings,
          )).update(content: '保留的旧版解释片段', status: 'complete');
          await ai.save(answer);
          final filterVersion = (await store.filterPolicy(old)).version;
          final note = await notes.add(
            old,
            '我的原始点子仍需保留',
            [],
            explanationId: contextKind == 'legacy' ? answer.id : null,
            excerpt: contextKind == 'legacy' ? answer.content : '',
            attachments: [
              if (contextKind == 'original')
                IdeaAttachment.original(source, filterVersion: filterVersion),
              if (contextKind == 'ai')
                IdeaAttachment.ai(
                  answer,
                  answer.content,
                  filterVersion: filterVersion,
                ),
            ],
          );
          final sent = <List<Map<String, String>>>[];
          final delayed = DelayedVault();
          final vault = duringKeyLookup
              ? delayed
              : (MemoryVault()..values[profile.id] = 'synthetic-key');
          final session = IdeaSession(
            notes,
            ai,
            vault,
            checkSource: (_, _) async {},
            scopeRevision: () => 0,
            available: () => true,
            requestFactory: () => ImmediateRequest(sent.add),
          );
          addTearDown(session.dispose);
          if (duringKeyLookup) {
            final rejected = expectLater(
              session.discuss(note),
              throwsStateError,
            );
            await delayed.ready.future;
            await cleanup.commit(await cleanup.inspect(old));
            delayed.release.complete('synthetic-key');
            await rejected;
          } else {
            await cleanup.commit(await cleanup.inspect(old));
            await expectLater(session.discuss(note), throwsStateError);
          }
          expect(sent, isEmpty);
          expect((await notes.byId(note.id))!.body, note.body);
          expect((await ai.byId(answer.id))!.content, answer.content);
          expect(await notes.runs(old, ideaId: note.id), isEmpty);
          expect(await scalar('SELECT count(*) n FROM ai_usage_attempts'), 0);
        },
      );
    }
  }

  test('removed source in frozen idea history stays blocked after the current attachment is removed; a fresh personal discussion remains available', () async {
    final ai = AiRepository(store), notes = IdeaRepository(store);
    const settings = CompanionSettings(profileId: 'offline', strict: false);
    await ai.saveProfile(profile);
    await ai.saveSettings(old, settings);
    final source = await store.selection(old, 0, 5);
    final answer = (await ai.create(
      source,
      profile,
      settings,
    )).update(content: '保存的旧原文解释', status: 'complete');
    await ai.save(answer);
    final note = await notes.add(
      old,
      '我的独立点子',
      [],
      attachments: [
        IdeaAttachment.ai(
          answer,
          answer.content,
          filterVersion: (await store.filterPolicy(old)).version,
        ),
      ],
    );
    final sent = <List<Map<String, String>>>[];
    final session = IdeaSession(
      notes,
      ai,
      MemoryVault()..values[profile.id] = 'synthetic-key',
      checkSource: (_, _) async {},
      scopeRevision: () => 0,
      available: () => true,
      requestFactory: () => ImmediateRequest(sent.add),
    );
    addTearDown(session.dispose);
    await session.discuss(note);
    final previous = session.current!;
    expect(previous.status, 'complete');
    await notes.edit(
      note.id,
      title: note.title,
      body: note.body,
      tags: note.tags,
      attachments: [],
    );
    final personal = (await notes.byId(note.id))!;
    await cleanup.commit(await cleanup.inspect(old));
    sent.clear();
    final attempts = await scalar('SELECT count(*) n FROM ai_usage_attempts');
    await expectLater(
      session.discuss(personal, parent: previous),
      throwsStateError,
    );
    expect(sent, isEmpty);
    expect(await scalar('SELECT count(*) n FROM ai_usage_attempts'), attempts);
    await session.discuss(personal);
    expect(sent, hasLength(1));
    expect(jsonEncode(sent.single), contains(personal.body));
    expect(jsonEncode(sent.single), isNot(contains(answer.content)));
    expect((await notes.run(previous.id))!.content, previous.content);
    expect((await notes.byId(note.id))!.body, note.body);
  });

  test('historical-source cleanup removes canonical payload and originals while preserving user data, IDs, read evidence and usage', () async {
    final ai = AiRepository(store), notes = IdeaRepository(store);
    final answer = (await ai.create(
      await store.selection(old, 0, 5),
      profile,
      const CompanionSettings(),
    )).update(content: '保留的历史解读正文', status: 'complete');
    await ai.save(answer);
    final note = await notes.add(
      old,
      '保留自己的想法',
      ['标签'],
      explanationId: answer.id,
      excerpt: '保存的解释片段',
    );
    final attempt = await store.beginUsageAttempt(
      bookId: old,
      callId: 'offline-history',
      attempt: 1,
      task: 'explain',
      profileId: profile.id,
      profileName: profile.name,
      model: profile.model,
      inputBytes: 12,
      messageCount: 2,
      outputLimit: 100,
    );
    await store.updateUsageAttempt(
      attempt,
      outputBytes: 12,
      reportedTotal: 9,
      state: 'complete',
    );
    await store.customStatement(
      'INSERT INTO markdown_assets VALUES(?,?,?,?,?)',
      [
        old,
        'synthetic.png',
        utf8.encode('synthetic image bytes'),
        'synthetic',
        '',
      ],
    );
    for (final directory in ['.bandu-epub-cache', '.bandu-comic-cache']) {
      final cache = await Directory('${originals.path}/$directory/old.txt')
          .create(recursive: true);
      await File('${cache.path}/synthetic-image').writeAsString('cached');
    }
    final fingerprint = (await store.originalFingerprint(old))!.fingerprint;
    final read = await store.readRanges(old, 0, text.length);
    final removals = <Set<int>>[];
    final listener = store.sourceRemovals.listen(removals.add);
    try {
      final page = await cleanup.page(current);
      expect(page.entries.map((entry) => entry.bookId), [old]);
      expect(page.entries.single.revision, 1);
      expect(page.hasMore, false);
      final preview = await cleanup.inspect(old);
      expect(preview.references['ideas'], 1);
      expect(preview.references['explanations'], 1);
      expect(preview.references['quotes'], 1);
      expect(preview.canonicalBytes, greaterThan(utf8.encode(text).length));
      expect(preview.exclusiveOriginalBytes, fingerprint.bytes);
      expect(preview.sharedOriginalBytes, 0);
      final receipt = await cleanup.commit(preview);
      expect(receipt.bookId, old);
      expect(receipt.filesPending, false);
      expect(removals, [
        {old},
      ]);
      expect(await store.sourceRemoved(old), true);
      expect(await File(oldPath).exists(), false);
      expect(await File(currentPath).readAsString(), '新序。$text');
      expect(
        await Directory('${originals.path}/.bandu-epub-cache/old.txt').exists(),
        false,
      );
      expect(
        await Directory('${originals.path}/.bandu-comic-cache/old.txt')
            .exists(),
        false,
      );
      expect(
        await scalar('SELECT count(*) n FROM blocks WHERE book_id=?', [
          Variable(old),
        ]),
        0,
      );
      expect(
        await scalar('SELECT count(*) n FROM markdown_assets WHERE book_id=?', [
          Variable(old),
        ]),
        0,
      );
      expect(
        await scalar('SELECT count(*) n FROM recall_chunks WHERE book_id=?', [
          Variable(old),
        ]),
        0,
      );
      expect(await scalar('SELECT count(*) n FROM recall_fts'), 0);
      expect((await notes.byId(note.id))!.body, note.body);
      expect((await notes.byId(note.id))!.excerpt, '保存的解释片段');
      expect((await ai.byId(answer.id))!.content, '保留的历史解读正文');
      expect(
        await scalar('SELECT count(*) n FROM quotes WHERE book_id=?', [
          Variable(old),
        ]),
        1,
      );
      expect(
        (await store.readRanges(
          old,
          0,
          text.length,
        )).map((r) => [r.start, r.end]),
        read.map((r) => [r.start, r.end]),
      );
      expect((await store.readingState(old)).offset, text.length);
      expect((await store.originalFingerprint(old))!.fingerprint, fingerprint);
      expect((await store.bookVersion(old)).currentBookId, current);
      final identity = (await ShelfRepository(store, root).byId(old))!.book;
      expect(identity.path, oldPath);
      expect(identity.units, text.length);
      expect(identity.blocks, 1);
      expect((await store.usageTotals()).attempts, 1);
      expect((await store.usageTotals()).reportedTokens, 9);
      expect(
        await store.customSelect('PRAGMA foreign_key_check').get(),
        isEmpty,
      );
      await expectLater(cleanup.inspect(old), throwsStateError);
    } finally {
      await listener.cancel();
    }
  });

  test('transaction cancellation restores canonical data, FTS and read evidence without publishing a cleanup event or file intent', () async {
    final review = await cleanup.inspect(old);
    var cancelled = false;
    final events = <Set<int>>[];
    final subscription = store.sourceRemovals.listen(events.add);
    try {
      await expectLater(
        cleanup.commit(
          review,
          cancelled: () => cancelled,
          onProgress: (section, done, total) {
            if (section == '提交旧来源清理') {
              cancelled = true;
            }
          },
        ),
        throwsStateError,
      );
      expect(await store.sourceRemoved(old), false);
      expect((await store.selection(old, 0, text.length)).text, text);
      expect(
        await scalar('SELECT count(*) n FROM recall_chunks WHERE book_id=?', [
          Variable(old),
        ]),
        greaterThan(0),
      );
      expect(await scalar('SELECT count(*) n FROM recall_fts'), greaterThan(0));
      expect(await scalar('SELECT count(*) n FROM file_cleanup'), 0);
      expect((await store.readStatistics(old)).units, text.length);
      expect(await File(oldPath).readAsString(), text);
      expect(events, isEmpty);
    } finally {
      await subscription.cancel();
    }
  });

  test('current versions and unverified sources cannot be cleared, while shared originals preserve every other source', () async {
    await expectLater(cleanup.inspect(current), throwsStateError);
    await store.customStatement(
      'DELETE FROM original_fingerprints WHERE book_id=?',
      [old],
    );
    await expectLater(cleanup.inspect(old), throwsStateError);
    final bytes = utf8.encode(text);
    await store.saveOriginalFingerprint(
      old,
      'old.txt',
      'txt',
      SourceFingerprint(sha256.convert(bytes).toString(), bytes.length),
    );
    final shared = await store.addBook('独立共享书', oldPath);
    await store.addBlocks(shared, [const TextBlock(0, 0, text)]);
    await store.setState(shared, 'ready');
    final cache = await Directory('${originals.path}/.bandu-epub-cache/old.txt')
        .create(recursive: true);
    await File('${cache.path}/image').writeAsString('shared cache');
    final preview = await cleanup.inspect(old);
    expect(preview.sharedOriginal, true);
    expect(preview.exclusiveOriginalBytes, 0);
    expect(preview.sharedOriginalBytes, utf8.encode(text).length);
    final receipt = await cleanup.commit(preview);
    expect(receipt.originalBytes, 0);
    expect(receipt.filesPending, false);
    expect(await File(oldPath).exists(), true);
    expect(await File('${cache.path}/image').readAsString(), 'shared cache');
    expect((await store.selection(shared, 0, text.length)).text, text);
    expect(await store.sourceRemoved(old), true);
    expect(
      await scalar('SELECT count(*) n FROM blocks WHERE book_id=?', [
        Variable(old),
      ]),
      0,
    );
    expect(await scalar('SELECT count(*) n FROM file_cleanup'), 0);
  });

  test('new notes and changed source files invalidate a reviewed cleanup without removing anything', () async {
    final review = await cleanup.inspect(old);
    await IdeaRepository(store).add(current, '预览后新增点子', []);
    await expectLater(cleanup.commit(review), throwsStateError);
    final refreshed = await cleanup.inspect(old);
    await File(oldPath).writeAsString('同一路径的新文件');
    await expectLater(cleanup.commit(refreshed), throwsStateError);
    expect(await store.sourceRemoved(old), false);
    expect((await store.selection(old, 0, text.length)).text, text);
    expect(await File(oldPath).readAsString(), '同一路径的新文件');
  });

  test('late writes cannot rebuild canonical, format or FTS records, replace book identity or promote the removed version', () async {
    await cleanup.commit(await cleanup.inspect(old));
    for (final sql in [
      "INSERT INTO blocks VALUES($old,0,0,'迟到正文')",
      'INSERT OR REPLACE INTO markdown_format VALUES($old,2)',
      'INSERT OR REPLACE INTO epub_format VALUES($old,2)',
      'INSERT INTO recall_state VALUES($old,0,0)',
      "INSERT INTO recall_chunks(book_id,ordinal,start,end,body) VALUES($old,0,0,2,'迟到')",
      "INSERT INTO epub_chapter_documents VALUES($old,0,'old.xhtml')",
      "UPDATE books SET path='changed.txt' WHERE id=$old",
      "UPDATE books SET units=0 WHERE id=$old",
      "UPDATE original_fingerprints SET sha256='${'f' * 64}' WHERE book_id=$old",
      'UPDATE book_families SET current_book_id=$old WHERE current_book_id=$current',
      'INSERT OR REPLACE INTO book_families(id,current_book_id) SELECT id,current_book_id FROM book_families WHERE current_book_id=$current',
    ]) {
      await expectLater(store.customStatement(sql), throwsA(isA<Exception>()));
    }
    await store.customStatement("UPDATE books SET title='仍可改显示名称' WHERE id=?", [
      old,
    ]);
    expect(
      (await ShelfRepository(store, root).byId(old))!.book.title,
      '仍可改显示名称',
    );
    expect(
      await scalar('SELECT count(*) n FROM blocks WHERE book_id=?', [
        Variable(old),
      ]),
      0,
    );
    expect(await scalar('SELECT count(*) n FROM recall_fts'), 0);
    expect((await store.bookVersion(old)).currentBookId, current);
  });

  test('safe queued deletion refuses a replacement file and retries after the verified original returns', () async {
    final review = await cleanup.inspect(old);
    var replaced = false;
    final subscription = store.sourceRemovals.listen((_) {
      File(oldPath).writeAsStringSync('后来替换到相同路径的新文件');
      replaced = true;
    });
    try {
      final result = await cleanup.commit(review);
      expect(replaced, true);
      expect(result.filesPending, true);
      expect(await store.sourceRemoved(old), true);
      expect(await File(oldPath).readAsString(), '后来替换到相同路径的新文件');
      expect(await scalar('SELECT count(*) n FROM file_cleanup'), 3);
      await File(oldPath).writeAsString(text);
      await ShelfRepository(store, root).cleanup();
      expect(await File(oldPath).exists(), false);
      expect(await scalar('SELECT count(*) n FROM file_cleanup'), 0);
    } finally {
      await subscription.cancel();
    }
  });

  test('oversized or deeply nested reference metadata refuses cleanup without loading generated bodies', () async {
    final notes = IdeaRepository(store);
    final note = await notes.add(current, '无关书籍的点子', []);
    await store.customStatement('UPDATE ideas SET attachments=? WHERE id=?', [
      '["${'x' * SourceCleanup.metadataLimit}"]',
      note.id,
    ]);
    await expectLater(cleanup.inspect(old), throwsStateError);
    await store.customStatement('UPDATE ideas SET attachments=? WHERE id=?', [
      '${'[' * 33}0${']' * 33}',
      note.id,
    ]);
    await expectLater(cleanup.inspect(old), throwsStateError);
    expect(await store.sourceRemoved(old), false);
    expect(await File(oldPath).readAsString(), text);
    expect((await store.selection(old, 0, text.length)).text, text);
  });
}
