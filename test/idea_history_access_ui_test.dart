import 'dart:convert';

import 'package:bandu_reader/ai/chat_client.dart';
import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/ideas/repository.dart';
import 'package:bandu_reader/ideas/session.dart';
import 'package:bandu_reader/ui/ai_markdown.dart';
import 'package:bandu_reader/ui/idea_library.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'ai_repository_test.dart' show MemoryVault;
import 'helpers/reveal_control.dart';
import 'reading_workflow_test.dart' show settleDatabase, closeTestStore;

const secret = '历史回答的隐藏标记';
const quoteSecret = '旧 AI 引述的隐藏标记';

class _Vault extends MemoryVault {
  int reads = 0;
  @override
  Future<String?> read(String id) async {
    reads++;
    return super.read(id);
  }
}

class _Response extends ChatRequest {
  _Response(this.count);
  final void Function() count;
  @override
  Stream<ChatEvent> stream(
    ApiProfile profile,
    String key,
    List<Map<String, String>> messages, {
    Uri? testEndpoint,
  }) async* {
    count();
    yield const ChatEvent(text: secret);
    yield const ChatEvent(usage: 10, finish: 'stop');
  }
}

class _Fixture {
  final store = ReaderStore.forTest(NativeDatabase.memory());
  late final notes = IdeaRepository(store), ai = AiRepository(store);
  final vault = _Vault()..values['one'] = 'synthetic-only';
  late IdeaSession session;
  late int book;
  late Idea note;
  late IdeaRun run;
  bool allowed = true, summary = false;
  int revision = 0, requests = 0;
  Future<void> seed({bool asSummary = false}) async {
    summary = asSummary;
    book = await store.addBook('合成银狐', '/synthetic.txt');
    await store.addBlocks(book, [const TextBlock(0, 0, '银狐在桥边，仍需核对。')]);
    const profile = ApiProfile(
      id: 'one',
      name: '合成',
      baseUrl: 'https://example.invalid',
      model: 'offline',
      isDefault: true,
    );
    await ai.saveProfile(profile);
    final origin = await ai.create(
      await store.selection(book, 0, 5),
      profile,
      const CompanionSettings(profileId: 'one'),
    );
    await ai.save(origin.update(content: quoteSecret, status: 'complete'));
    note = await notes.add(
      book,
      '用户自己的猜想仍然保留',
      [],
      explanationId: origin.id,
      excerpt: quoteSecret,
    );
    session = IdeaSession(
      notes,
      ai,
      vault,
      checkSource: (_, _) async {
        if (!allowed) throw StateError('范围收紧');
      },
      scopeRevision: () => revision,
      available: () => true,
      requestFactory: () => _Response(() => requests++),
    );
    if (summary) {
      await session.summarize(book, [note.id]);
    } else {
      await session.discuss(note);
    }
    run = session.current!;
  }

  Widget page({String key = 'page'}) => MaterialApp(
    key: ValueKey(key),
    home: IdeaHistoryPage(
      repository: notes,
      session: session,
      bookId: book,
      idea: summary ? null : note,
    ),
  );
  Future<void> close(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    await settleDatabase(tester);
    session.dispose();
    await closeTestStore(tester, store);
  }
}

Finder _aiText(String text) =>
    find.byWidgetPredicate((w) => w is AiMarkdown && w.data.contains(text));
Finder _send() => find.byWidgetPredicate(
  (w) => w is IconButton && (w.tooltip == '发送点子追问' || w.tooltip == '发送总结追问'),
);

void main() {
  WidgetController.hitTestWarningShouldBeFatal = true;
  for (final size in [
    const Size(393, 852),
    const Size(852, 393),
    const Size(800, 1280),
    const Size(1280, 800),
  ]) {
    testWidgets(
      'strict history reveal does not widen read or dispatch scope at $size',
      (tester) async {
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1;
        tester.view.viewInsets = FakeViewPadding(
          bottom: size.width < 900 ? 150 : 0,
        );
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
          tester.view.resetViewInsets();
        });
        final f = _Fixture();
        await f.seed();
        f.allowed = false;
        try {
          final before =
              (await f.store.customSelect('SELECT * FROM read_ranges').get())
                  .map((r) => r.data)
                  .toList();
          final keyReads = f.vault.reads;
          await tester.pumpWidget(f.page());
          await settleDatabase(tester);
          expect(find.text('用户自己的猜想仍然保留'), findsOneWidget);
          expect(_aiText(secret), findsNothing);
          expect(_aiText(quoteSecret), findsNothing);
          expect(tester.widget<IconButton>(_send()).onPressed, isNull);
          final reveal = find.byKey(ValueKey('reveal-history-${f.run.id}'));
          await revealControl(tester, reveal);
          await tester.tap(reveal);
          await tester.pumpAndSettle();
          await tester.tap(find.widgetWithText(TextButton, '取消'));
          await tester.pumpAndSettle();
          expect(_aiText(secret), findsNothing);
          await tester.tap(reveal);
          await tester.pumpAndSettle();
          await tester.tap(find.widgetWithText(FilledButton, '仍然查看'));
          await settleDatabase(tester);
          expect(_aiText(secret), findsOneWidget);
          expect(tester.widget<IconButton>(_send()).onPressed, isNull);
          final follow = find.descendant(
            of: find.byKey(ValueKey(f.run.id)),
            matching: find.widgetWithText(TextButton, '从此回答继续'),
          );
          expect(tester.widget<TextButton>(follow).onPressed, isNull);
          expect(f.requests, 1);
          expect(f.vault.reads, keyReads);
          final after =
              (await f.store.customSelect('SELECT * FROM read_ranges').get())
                  .map((r) => r.data)
                  .toList();
          expect(after, before);
          // A later scope revision revokes the temporary reveal on the same page.
          f.revision++;
          for (final state in [
            AppLifecycleState.inactive,
            AppLifecycleState.hidden,
            AppLifecycleState.paused,
            AppLifecycleState.hidden,
            AppLifecycleState.inactive,
            AppLifecycleState.resumed,
          ]) {
            tester.binding.handleAppLifecycleStateChanged(state);
          }
          await settleDatabase(tester);
          expect(_aiText(secret), findsNothing);
          // The quoted AI excerpt is a separate reveal; the reader's own text stays visible.
          final quoteTile = find.text('带入的 AI 解读 · #${f.note.explanationId}');
          await revealControl(tester, quoteTile, delta: -100);
          await tester.tap(quoteTile);
          await tester.pumpAndSettle();
          expect(_aiText(quoteSecret), findsNothing);
          final quoteReveal = find.byKey(
            ValueKey('reveal-history-${-f.note.id}'),
          );
          await revealControl(tester, quoteReveal);
          await tester.tap(quoteReveal);
          await tester.pumpAndSettle();
          await tester.tap(find.widgetWithText(FilledButton, '仍然查看'));
          await settleDatabase(tester);
          expect(_aiText(quoteSecret), findsOneWidget);
          expect(_aiText(secret), findsNothing);
          expect(tester.widget<IconButton>(_send()).onPressed, isNull);
          expect(f.requests, 1);
          expect(f.vault.reads, keyReads);
          expect((await f.store.usageTotals()).attempts, 1);
          expect(tester.takeException(), isNull);
        } finally {
          await f.close(tester);
        }
      },
      variant: TargetPlatformVariant({
        TargetPlatform.windows,
        TargetPlatform.android,
      }),
    );
  }
  testWidgets(
    'revealing damaged snapshot metadata shows AI text without unsafe JSON casts',
    (tester) async {
      final f = _Fixture();
      await f.seed(asSummary: true);
      try {
        await f.store.customStatement(
          'UPDATE idea_runs SET snapshot=? WHERE id=?',
          [
            jsonEncode({
              'notes': [
                {'id': f.note.id, 'body': 42, 'excerpt': 99},
              ],
              'summaryEdit': {
                'id': 'invalid',
                'body': {'not': 'text'},
              },
            }),
            f.run.id,
          ],
        );
        await tester.pumpWidget(f.page());
        await settleDatabase(tester);
        expect(_aiText(secret), findsNothing);
        final reveal = find.byKey(ValueKey('reveal-history-${f.run.id}'));
        await revealControl(tester, reveal);
        await tester.tap(reveal);
        await tester.pumpAndSettle();
        await tester.tap(find.widgetWithText(FilledButton, '仍然查看'));
        await settleDatabase(tester);
        expect(_aiText(secret), findsOneWidget);
        expect(tester.widget<IconButton>(_send()).onPressed, isNull);
        expect(f.requests, 1);
        expect(tester.takeException(), isNull);
      } finally {
        await f.close(tester);
      }
    },
  );
  testWidgets(
    'a scope change while the reveal dialog is open cannot authorize the old reveal',
    (tester) async {
      final f = _Fixture();
      await f.seed();
      f.allowed = false;
      try {
        await tester.pumpWidget(f.page());
        await settleDatabase(tester);
        final reveal = find.byKey(ValueKey('reveal-history-${f.run.id}'));
        await revealControl(tester, reveal);
        await tester.tap(reveal);
        await tester.pumpAndSettle();
        f.revision++;
        for (final state in [
          AppLifecycleState.inactive,
          AppLifecycleState.hidden,
          AppLifecycleState.paused,
          AppLifecycleState.hidden,
          AppLifecycleState.inactive,
          AppLifecycleState.resumed,
        ]) {
          tester.binding.handleAppLifecycleStateChanged(state);
        }
        await tester.pump(const Duration(milliseconds: 300));
        await tester.tap(find.widgetWithText(FilledButton, '仍然查看'));
        await settleDatabase(tester);
        expect(_aiText(secret), findsNothing);
        expect(f.requests, 1);
        expect(tester.widget<IconButton>(_send()).onPressed, isNull);
        expect(tester.takeException(), isNull);
      } finally {
        await f.close(tester);
      }
    },
  );
}
