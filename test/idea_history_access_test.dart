import 'dart:convert';
import 'dart:async';

import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/core/text_filter_policy.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/ideas/history_access.dart';
import 'package:bandu_reader/ideas/repository.dart';
import 'package:bandu_reader/ideas/session.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

import 'ai_repository_test.dart' show MemoryVault;
import 'conversation_test.dart' show ImmediateRequest;

void main() {
  late ReaderStore store;
  late AiRepository ai;
  late IdeaRepository notes;
  late IdeaSession session;
  late IdeaHistoryAccess access;
  late int book;
  late Idea note;
  late IdeaRun summary;
  var allowed = true, revision = 0, requests = 0, checks = 0;
  const profile = ApiProfile(
    id: 'one',
    name: '合成',
    baseUrl: 'https://example.invalid',
    model: 'offline',
    isDefault: true,
  );
  setUp(() async {
    store = ReaderStore.forTest(NativeDatabase.memory());
    ai = AiRepository(store);
    notes = IdeaRepository(store);
    book = await store.addBook('合成银狐', '/synthetic.txt');
    await store.addBlocks(book, [const TextBlock(0, 0, '银狐守桥，仍需核对。')]);
    await ai.saveProfile(profile);
    await ai.saveSettings(book, const CompanionSettings(profileId: 'one'));
    allowed = true;
    revision = 0;
    requests = 0;
    checks = 0;
    Future<void> check(
      SourceSelection source,
      CompanionSettings settings,
    ) async {
      checks++;
      if (!allowed) throw StateError('超出当前范围');
    }

    session = IdeaSession(
      notes,
      ai,
      MemoryVault()..values['one'] = 'synthetic-only',
      checkSource: check,
      scopeRevision: () => revision,
      available: () => true,
      requestFactory: () => ImmediateRequest((_) => requests++),
    );
    access = IdeaHistoryAccess(
      notes,
      ai,
      checkSource: check,
      scopeRevision: () => revision,
    );
    final origin = await ai.create(
      await store.selection(book, 0, 4),
      profile,
      const CompanionSettings(profileId: 'one'),
    );
    await ai.save(origin.update(content: '银狐可能守桥。', status: 'complete'));
    note = await notes.add(
      book,
      '仅为猜想',
      [],
      explanationId: origin.id,
      excerpt: '银狐可能守桥。',
    );
    await session.summarize(book, [note.id]);
    summary = session.current!;
  });
  tearDown(() async {
    session.dispose();
    await store.close();
  });

  test(
    'permitted history and note checks never dispatch or reserve paid work',
    () async {
      final before = (await store.usageTotals()).attempts;
      expect(await access.runWarning(summary), isNull);
      expect(await access.noteWarning(note), isNull);
      expect(checks, greaterThan(0));
      expect(requests, 1);
      expect((await store.usageTotals()).attempts, before);
    },
  );
  test('tightened current reading scope folds old AI-derived history and quoted excerpt', () async {
    allowed = false;
    expect(await access.runWarning(summary), isNotNull);
    expect(await access.noteWarning(note), isNotNull);
    expect(requests, 1);
  });
  test(
    'raw user hypotheses do not turn into read evidence or paid work',
    () async {
      final plain = await notes.add(book, '也许未来会发生某事，只是猜想', []);
      allowed = false;
      final before = checks;
      expect(await access.noteWarning(plain), isNull);
      expect(checks, before);
      expect(requests, 1);
    },
  );
  test('strict display rejects an older relaxed ancestor beyond the recent-message window', () async {
    var parent = summary;
    for (var i = 0; i < 15; i++) {
      final row = await notes.createRun(
        bookId: book,
        parentId: parent.id,
        kind: 'summary',
        question: '合成$i',
        snapshot: summary.snapshot,
        settings: summary.settings,
        model: 'offline',
      );
      await notes.output(row.id, '合成回答', 'complete', '', null);
      parent = (await notes.run(row.id))!;
    }
    await store.customStatement('UPDATE idea_runs SET settings=? WHERE id=?', [
      jsonEncode(const CompanionSettings(strict: false).toJson()),
      summary.id,
    ]);
    expect(await access.runWarning(parent), contains('非严格模式'));
    expect(requests, 1);
  });
  test('relaxed display remains readable while stricter mode folds the same old branch', () async {
    await store.customStatement('UPDATE idea_runs SET settings=? WHERE id=?', [
      jsonEncode(const CompanionSettings(strict: false).toJson()),
      summary.id,
    ]);
    final old = (await notes.run(summary.id))!;
    await ai.saveSettings(
      book,
      const CompanionSettings(profileId: 'one', strict: false),
    );
    expect(await access.runWarning(old), isNull);
    await ai.saveSettings(book, const CompanionSettings(profileId: 'one'));
    expect(await access.runWarning(old), isNotNull);
    expect(requests, 1);
  });
  test('filter removal still marks an old filtered summary as unavailable by default', () async {
    await store.saveTextFilters(book, [const TextFilterRule('广告')]);
    final plain = await notes.add(book, '单独的想法', []);
    await session.summarize(book, [plain.id]);
    final old = session.current!;
    await store.saveTextFilters(book, []);
    expect(await access.runWarning(old), contains('旧过滤规则'));
    expect(requests, 2);
  });
  test('changed canonical text cannot authorize an old AI excerpt', () async {
    await store.customStatement('UPDATE blocks SET body=? WHERE book_id=?', [
      '狼狐守桥，仍需核对。',
      book,
    ]);
    expect(await access.noteWarning(note), isNotNull);
    expect(await access.runWarning(summary), isNotNull);
    expect(requests, 1);
  });
  test('scope changes during read-only inspection cannot produce a current permission', () async {
    final changing = IdeaHistoryAccess(
      notes,
      ai,
      checkSource: (_, _) async {
        revision++;
      },
      scopeRevision: () => revision,
    );
    expect(await changing.noteWarning(note), contains('阅读范围已变化'));
    expect(await changing.runWarning(summary), contains('阅读范围已变化'));
    expect(requests, 1);
  });
  test(
    'missing branch parents and malformed source snapshots stay folded',
    () async {
      final child = await notes.createRun(
        bookId: book,
        kind: 'summary',
        question: '合成',
        snapshot: summary.snapshot,
        settings: summary.settings,
        model: 'offline',
      );
      await notes.output(child.id, '合成回答', 'complete', '', null);
      await store.customStatement('PRAGMA foreign_keys=OFF');
      await store.customStatement(
        'UPDATE idea_runs SET parent_id=? WHERE id=?',
        [999999, child.id],
      );
      expect(await access.runWarning((await notes.run(child.id))!), isNotNull);
      for (final snapshot in [
        '{}',
        jsonEncode({
          'notes': [
            {'body': 42},
          ],
        }),
        'x' * 256001,
      ]) {
        await store.customStatement(
          'UPDATE idea_runs SET snapshot=?,parent_id=NULL WHERE id=?',
          [snapshot, child.id],
        );
        expect(
          await access.runWarning((await notes.run(child.id))!),
          isNotNull,
        );
      }
      expect(requests, 1);
    },
  );
  test('revealing old history cannot bypass dispatch invalidation after removing all filters', () async {
    await store.saveTextFilters(book, [const TextFilterRule('广告')]);
    final plain = await notes.add(book, '原始猜想', []);
    await session.discuss(plain);
    final old = session.current!;
    await store.saveTextFilters(book, []);
    expect(await access.runWarning(old), isNotNull);
    await expectLater(session.discuss(plain, parent: old), throwsStateError);
    expect(requests, 2);
    expect((await notes.run(old.id))!.content, old.content);
  });
  test('cancelled page inspection stops before reading further ancestors or source references', () async {
    final child = await notes.createRun(
      bookId: book,
      parentId: summary.id,
      kind: 'summary',
      question: '合成子记录',
      snapshot: summary.snapshot,
      settings: summary.settings,
      model: 'offline',
    );
    await notes.output(child.id, '合成回答', 'complete', '', null);
    final entered = Completer<void>(), release = Completer<void>();
    var stopped = false, sourceChecks = 0;
    final cancellable = IdeaHistoryAccess(
      notes,
      ai,
      checkSource: (_, _) async {
        sourceChecks++;
        if (!entered.isCompleted) entered.complete();
        await release.future;
      },
      scopeRevision: () => revision,
    );
    final pending = cancellable.runWarning(
      (await notes.run(child.id))!,
      cancelled: () => stopped,
    );
    await entered.future;
    stopped = true;
    release.complete();
    expect(await pending, contains('已停止'));
    expect(sourceChecks, 1);
    expect(requests, 1);
  });
}
