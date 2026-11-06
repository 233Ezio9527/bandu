import 'dart:convert';

import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/core/read_scope.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/core/text_filter_policy.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/ideas/attachment.dart';
import 'package:bandu_reader/ideas/history_access.dart';
import 'package:bandu_reader/ideas/repository.dart';
import 'package:bandu_reader/ideas/session.dart';
import 'package:bandu_reader/ideas/summary_context.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

import 'ai_repository_test.dart' show MemoryVault;
import 'conversation_test.dart' show ImmediateRequest;

class _PreflightVault extends MemoryVault {
  _PreflightVault(this.hook);
  final Future<void> Function() hook;
  @override
  Future<String?> read(String id) async {
    await hook();
    return 'synthetic-only';
  }
}

void main() {
  late ReaderStore store;
  late AiRepository ai;
  late IdeaRepository notes;
  late IdeaSession session;
  late int first, second;
  late Idea one, two;
  late List<List<Map<String, String>>> sent;
  setUp(() async {
    store = ReaderStore.forTest(NativeDatabase.memory());
    ai = AiRepository(store);
    notes = IdeaRepository(store);
    first = await store.addBook('甲书', '/synthetic-a.txt');
    second = await store.addBook('乙书', '/synthetic-b.txt');
    await ai.saveProfile(
      const ApiProfile(
        id: 'offline',
        name: '离线',
        baseUrl: 'https://example.invalid',
        model: 'synthetic',
        isDefault: true,
      ),
    );
    for (final id in [first, second]) {
      await store.addBlocks(id, [
        const TextBlock(0, 0, '0123456789ABCDEFGHIJ'),
      ]);
      await store.markRead(id, [const SourceRange(0, 5)]);
      await store.saveReadingState(id, const ReadingState(offset: 5));
      await ai.saveSettings(id, const CompanionSettings(profileId: 'offline'));
    }
    one = await notes.add(
      first,
      '甲书的个人猜测',
      ['桥'],
      attachments: [
        IdeaAttachment.original(
          await store.selection(first, 0, 5),
          filterVersion: (await store.filterPolicy(first)).version,
        ),
      ],
    );
    two = await notes.add(
      second,
      '乙书的个人猜测',
      ['桥'],
      attachments: [
        IdeaAttachment.original(
          await store.selection(second, 0, 5),
          filterVersion: (await store.filterPolicy(second)).version,
        ),
      ],
    );
    sent = [];
    session = IdeaSession(
      notes,
      ai,
      MemoryVault()..values['offline'] = 'synthetic-only',
      checkSource: (_, _) async => throw StateError('跨书任务不能借用当前视口权限'),
      scopeRevision: () => 0,
      available: () => true,
      requestFactory: () => ImmediateRequest(sent.add),
    );
  });
  tearDown(() async {
    session.dispose();
    await store.close();
  });

  test('cross-book summary keeps per-book sources and charges only the selected owner', () async {
    await session.summarizeAcrossBooks(second, [one.id, two.id]);
    final run = session.current!;
    expect(run.status, 'complete');
    expect(run.bookId, second);
    expect(summarySnapshotNotes(run).map((n) => n.bookId), [first, second]);
    expect(sent.single.first['content'], contains('严格防剧透'));
    expect(jsonDecode(sent.single[1]['content']!)['原始点子'], hasLength(2));
    final rows = await store
        .customSelect('SELECT DISTINCT book_id FROM ai_usage_attempts')
        .get();
    expect(rows.map((row) => row.read<int>('book_id')), [second]);
    expect((await notes.byId(one.id))!.body, one.body);
    final access = IdeaHistoryAccess(
      notes,
      ai,
      checkSource: (_, _) async => throw StateError('视口不可借用'),
      scopeRevision: () => 0,
    );
    expect(await access.runWarning(run), isNull);
  });

  test('rewinding a closed source denies later read text until historical mode is explicit', () async {
    await store.markRead(second, [const SourceRange(0, 15)]);
    await store.saveReadingState(second, const ReadingState(offset: 0));
    await expectLater(
      session.summarizeAcrossBooks(first, [one.id, two.id]),
      throwsStateError,
    );
    expect(sent, isEmpty);
    expect((await store.usageTotals()).attempts, 0);
    await ai.saveSettings(
      second,
      const CompanionSettings(profileId: 'offline', historicalRead: true),
    );
    await session.summarizeAcrossBooks(first, [one.id, two.id]);
    expect(session.current!.status, 'complete');
    expect(sent, hasLength(1));
  });

  test('closed source book cannot use unvisited future text', () async {
    final future = await notes.add(
      second,
      '尚未核验的猜想',
      [],
      attachments: [
        IdeaAttachment.original(
          await store.selection(second, 10, 15),
          filterVersion: (await store.filterPolicy(second)).version,
        ),
      ],
    );
    await expectLater(
      session.summarizeAcrossBooks(first, [one.id, future.id]),
      throwsStateError,
    );
    expect(sent, isEmpty);
    expect((await store.usageTotals()).attempts, 0);
  });

  test(
    'permissive owner cannot relax another source book strict policy',
    () async {
      await ai.saveSettings(
        first,
        const CompanionSettings(profileId: 'offline', strict: false),
      );
      await session.summarizeAcrossBooks(first, [one.id, two.id]);
      expect(sent.single.first['content'], contains('严格防剧透'));
      final source =
          jsonDecode(session.current!.snapshot)['sourceBooks'] as List;
      expect(source.map((b) => b['settings']['strict']), [false, true]);
    },
  );

  test('follow-up freezes notes and settings; changed source settings block further dispatch', () async {
    await session.summarizeAcrossBooks(first, [one.id, two.id]);
    final initial = session.current!;
    await notes.edit(two.id, title: '', body: '后来的新猜想', tags: []);
    await session.followSummary(initial, '只整理刚才那版');
    expect(session.current!.parentId, initial.id);
    expect(summarySnapshotNotes(session.current!)[1].body, two.body);
    expect(sent, hasLength(2));
    await ai.saveSettings(
      second,
      const CompanionSettings(profileId: 'offline', strict: false),
    );
    await expectLater(session.followSummary(initial, '继续'), throwsStateError);
    expect(sent, hasLength(2));
    final access = IdeaHistoryAccess(
      notes,
      ai,
      checkSource: (_, _) async {},
      scopeRevision: () => 0,
    );
    expect(await access.runWarning(initial), contains('设置'));
  });

  test(
    'ordinary summary still rejects other books and owner must be a source',
    () async {
      await expectLater(
        session.summarize(first, [one.id, two.id]),
        throwsStateError,
      );
      await expectLater(
        session.summarizeAcrossBooks(first, [two.id]),
        throwsStateError,
      );
      expect(sent, isEmpty);
      expect((await store.usageTotals()).attempts, 0);
    },
  );

  test(
    'source metadata cannot omit or add books in a frozen summary',
    () async {
      await session.summarizeAcrossBooks(first, [one.id, two.id]);
      final original = session.current!;
      final snapshot = jsonDecode(original.snapshot) as Map<String, dynamic>;
      (snapshot['sourceBooks'] as List).removeLast();
      final malformed = await notes.createRun(
        bookId: first,
        kind: 'summary',
        question: 'synthetic',
        snapshot: jsonEncode(snapshot),
        settings: original.settings,
        model: original.model,
      );
      expect(() => summarySnapshotNotes(malformed), throwsStateError);
    },
  );

  for (final change in ['settings', 'filter', 'pause', 'recycle']) {
    test(
      'a non-owner source $change during key lookup prevents dispatch',
      () async {
        session.dispose();
        session = IdeaSession(
          notes,
          ai,
          _PreflightVault(() async {
            switch (change) {
              case 'settings':
                await ai.saveSettings(
                  second,
                  const CompanionSettings(profileId: 'offline', strict: false),
                );
              case 'filter':
                await store.saveTextFilters(second, [
                  const TextFilterRule('12'),
                ]);
              case 'pause':
                session.pauseBook(second);
              case 'recycle':
                await store.customStatement(
                  "INSERT INTO book_library(book_id,group_name,tags,cover,sort_key,trashed) VALUES(?,'','[]','',0,1) ON CONFLICT(book_id) DO UPDATE SET trashed=1",
                  [second],
                );
            }
          }),
          checkSource: (_, _) async {},
          scopeRevision: () => 0,
          available: () => true,
          requestFactory: () => ImmediateRequest(sent.add),
        );
        await expectLater(
          session.summarizeAcrossBooks(first, [one.id, two.id]),
          throwsStateError,
        );
        expect(sent, isEmpty);
        expect((await store.usageTotals()).attempts, 0);
        expect((await notes.byId(two.id))!.body, two.body);
      },
    );
  }

  test(
    'cross-book selection count and duplicate limits reject before paid work',
    () async {
      await expectLater(
        session.summarizeAcrossBooks(first, [one.id, one.id]),
        throwsStateError,
      );
      final ids = <int>[];
      for (var i = 0; i < 21; i++) {
        ids.add((await notes.add(i.isEven ? first : second, '想法 $i', [])).id);
      }
      await expectLater(
        session.summarizeAcrossBooks(first, ids),
        throwsStateError,
      );
      expect(sent, isEmpty);
      expect((await store.usageTotals()).attempts, 0);
    },
  );
}
