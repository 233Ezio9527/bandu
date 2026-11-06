import 'dart:async';

import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/core/draft_write_queue.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/ideas/discussion_draft.dart';
import 'package:bandu_reader/ideas/reply_identity.dart';
import 'package:bandu_reader/ideas/repository.dart';
import 'package:bandu_reader/ideas/session.dart';
import 'package:bandu_reader/ui/idea_library.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'ai_repository_test.dart' show MemoryVault;
import 'conversation_test.dart' show ImmediateRequest;
import 'helpers/real_ui_wait.dart';
import 'helpers/reveal_control.dart';
import 'idea_discussion_draft_branch_repro_test.dart' show choose, drain;
import 'reading_workflow_test.dart' show closeTestStore;

class _Drafts extends IdeaRepository {
  _Drafts(super.store);
  Completer<String>? pending;
  final entered = Completer<void>();
  String? lastSaved;
  @override
  Future<String> draft(String name) {
    final gate = pending;
    pending = null;
    if (gate != null) {
      entered.complete();
      return gate.future;
    }
    return super.draft(name);
  }

  @override
  Future<void> saveDraft(String name, String text) async {
    await super.saveDraft(name, text);
    lastSaved = text;
  }
}

class _Fixture {
  final store = ReaderStore.forTest(NativeDatabase.memory());
  late final notes = _Drafts(store), ai = AiRepository(store);
  final sent = <List<Map<String, String>>>[];
  late final session = IdeaSession(
    notes,
    ai,
    MemoryVault()..values['one'] = 'synthetic-only',
    checkSource: (_, _) async {},
    scopeRevision: () => 0,
    available: () => true,
    requestFactory: () => ImmediateRequest(sent.add),
  );
  late int book;
  late Idea note;
  late IdeaRun old, latest, foreign;
  String raw = '';
  Completer<String>? gate;
  String get name => 'reply:${note.id}';
  Finder get input => find.byKey(const ValueKey('idea-question'));
  Finder get send =>
      find.byWidgetPredicate((w) => w is IconButton && w.tooltip == '发送点子追问');
  bool canSend(WidgetTester t) => t.widget<IconButton>(send).onPressed != null;
  Future<void> seed(String Function(_Fixture) body, {bool held = false}) async {
    book = await store.addBook('离线分支', '/synthetic.txt');
    await ai.saveProfile(
      const ApiProfile(
        id: 'one',
        name: '合成接口',
        baseUrl: 'https://example.invalid',
        model: 'offline',
        isDefault: true,
      ),
    );
    note = await notes.add(book, '原始点子', []);
    await session.discuss(note);
    old = session.current!;
    await session.discuss(note);
    latest = session.current!;
    final other = await notes.add(book, '另一个点子', []);
    await session.discuss(other);
    foreign = session.current!;
    raw = body(this);
    await notes.saveDraft(name, raw);
    notes.lastSaved = null;
    sent.clear();
    if (held) {
      gate = Completer<String>();
      notes.pending = gate;
    }
  }

  Future<void> show(WidgetTester t) async {
    await t.pumpWidget(
      MaterialApp(
        home: IdeaHistoryPage(
          repository: notes,
          session: session,
          bookId: book,
          idea: note,
        ),
      ),
    );
    await waitForRealUi(
      t,
      () =>
          choose(latest.id).evaluate().isNotEmpty &&
          t.widget<TextButton>(choose(latest.id)).onPressed != null,
    );
  }

  Widget page() => MaterialApp(
    home: IdeaHistoryPage(
      repository: notes,
      session: session,
      bookId: book,
      idea: note,
    ),
  );

  Future<void> sendAndFinish(WidgetTester t) async {
    FocusManager.instance.primaryFocus?.unfocus();
    await revealControl(t, send);
    await t.tap(send);
    await waitForRealUi(t, () => !session.busy && sent.isNotEmpty);
  }

  Future<void> close(WidgetTester t) async {
    if (gate != null && !gate!.isCompleted) gate!.complete(raw);
    await t.pumpWidget(const SizedBox.shrink());
    session.dispose();
    await closeTestStore(t, store);
  }
}

void main() {
  WidgetController.hitTestWarningShouldBeFatal = true;
  testWidgets(
    'a legitimate discussion child keeps its creation identity through the next draft and reopen',
    (t) async {
      final f = _Fixture();
      await f.seed(
        (v) => DiscussionReplyDraft(
          'first valid follow',
          parentId: v.old.id,
          identity: ReplyDraftIdentity(parentCreated: v.old.created),
        ).encode(),
      );
      try {
        await f.show(t);
        await waitForRealUi(
          t,
          () =>
              find.textContaining('接续回答 #${f.old.id}').evaluate().isNotEmpty &&
              f.canSend(t),
        );
        await f.sendAndFinish(t);
        final child = f.session.current!;
        expect(child.parentId, f.old.id);
        await t.enterText(f.input, 'next draft belongs to the new child');
        await t.pumpWidget(const SizedBox.shrink());
        await drain(t, DraftIoQueue.drain(f.store));
        final saved = DiscussionReplyDraft.decode(
          await drain(t, IdeaRepository(f.store).draft(f.name)),
        );
        expect(saved.parentId, child.id);
        expect(saved.identity.parentCreated, child.created);
        expect(saved.unavailable, false);
        await t.pumpWidget(f.page());
        await waitForRealUi(
          t,
          () =>
              t.widget<TextField>(f.input).controller!.text == saved.text &&
              f.canSend(t),
        );
        await f.sendAndFinish(t);
        expect(f.session.current!.parentId, child.id);
        expect(f.sent, hasLength(2));
      } finally {
        await f.close(t);
      }
    },
  );
  testWidgets(
    'changing only branch during a pending read preserves the old question through immediate disposal',
    (t) async {
      final f = _Fixture();
      await f.seed(
        (v) => DiscussionReplyDraft(
          'original pending question',
          parentId: v.old.id,
          identity: ReplyDraftIdentity(parentCreated: v.old.created),
        ).encode(),
        held: true,
      );
      try {
        await f.show(t);
        expect(t.widget<TextField>(f.input).controller!.text, isEmpty);
        await revealControl(t, choose(f.latest.id));
        await t.tap(choose(f.latest.id));
        await t.pumpWidget(const SizedBox.shrink());
        f.gate!.complete(f.raw);
        await drain(t, DraftIoQueue.drain(f.store));
        final saved = DiscussionReplyDraft.decode(
          await drain(t, IdeaRepository(f.store).draft(f.name)),
        );
        expect(
          {'text': saved.text, 'parent': saved.parentId},
          {'text': 'original pending question', 'parent': f.latest.id},
        );
        expect(f.sent, isEmpty);
      } finally {
        await f.close(t);
      }
    },
  );
  testWidgets(
    'disposing during typed discussion restoration preserves latest text and original branch in the store queue',
    (t) async {
      final f = _Fixture();
      await f.seed(
        (v) => DiscussionReplyDraft(
          'old draft',
          parentId: v.old.id,
          identity: ReplyDraftIdentity(parentCreated: v.old.created),
        ).encode(),
        held: true,
      );
      try {
        await f.show(t);
        await t.enterText(f.input, 'last text before immediate disposal');
        await t.pumpWidget(const SizedBox.shrink());
        f.gate!.complete(f.raw);
        await drain(t, DraftIoQueue.drain(f.store));
        final saved = DiscussionReplyDraft.decode(
          await drain(t, IdeaRepository(f.store).draft(f.name)),
        );
        expect(saved.text, 'last text before immediate disposal');
        expect(saved.parentId, f.old.id);
        expect(f.sent, isEmpty);
      } finally {
        await f.close(t);
      }
    },
  );
  testWidgets(
    'failed discussion restoration refuses default dispatch until explicit reselection',
    (t) async {
      final f = _Fixture();
      await f.seed(
        (v) => DiscussionReplyDraft(
          'old draft',
          parentId: v.old.id,
          identity: ReplyDraftIdentity(parentCreated: v.old.created),
        ).encode(),
        held: true,
      );
      try {
        await f.show(t);
        await t.enterText(f.input, 'keep new text after failure');
        f.gate!.completeError(StateError('Synthetic draft read failure'));
        await waitForRealUi(t, () => find.text('草稿读取失败').evaluate().isNotEmpty);
        expect(f.canSend(t), false);
        await t.tap(f.send);
        expect(f.sent, isEmpty);
        await revealControl(t, choose(f.latest.id));
        await t.tap(choose(f.latest.id));
        await waitForRealUi(t, () => f.canSend(t));
        await f.sendAndFinish(t);
        expect(f.session.current!.parentId, f.latest.id);
        expect(f.session.current!.question, 'keep new text after failure');
      } finally {
        await f.close(t);
      }
    },
  );
  testWidgets(
    'pending typed discussion draft preserves selected parent and refuses early dispatch',
    (t) async {
      final f = _Fixture();
      await f.seed(
        (v) => DiscussionReplyDraft(
          'old draft',
          parentId: v.old.id,
          identity: ReplyDraftIdentity(parentCreated: v.old.created),
        ).encode(),
        held: true,
      );
      try {
        await f.show(t);
        expect(f.canSend(t), false);
        await t.enterText(f.input, 'pending new input');
        await t.pump(const Duration(milliseconds: 600));
        await t.tap(f.send);
        expect(f.sent, isEmpty);
        f.gate!.complete(f.raw);
        await waitForRealUi(
          t,
          () =>
              find.textContaining('接续回答 #${f.old.id}').evaluate().isNotEmpty &&
              f.canSend(t),
        );
        expect(
          t.widget<TextField>(f.input).controller!.text,
          'pending new input',
        );
        await f.sendAndFinish(t);
        expect(f.session.current!.parentId, f.old.id);
        expect(f.sent, hasLength(1));
      } finally {
        await f.close(t);
      }
    },
  );
  testWidgets(
    'pending legacy text edited by user is bound when history becomes ready',
    (t) async {
      final f = _Fixture();
      await f.seed((_) => 'legacy plain', held: true);
      try {
        await f.show(t);
        await t.enterText(f.input, 'new text while legacy is loading');
        await t.pump(const Duration(milliseconds: 600));
        f.gate!.complete(f.raw);
        await waitForRealUi(
          t,
          () =>
              f.canSend(t) &&
              DiscussionReplyDraft.decode(f.notes.lastSaved ?? '').hasSelection,
        );
        final saved = DiscussionReplyDraft.decode(f.notes.lastSaved!);
        expect(saved.parentId, f.latest.id);
        expect(saved.text, 'new text while legacy is loading');
        await f.sendAndFinish(t);
        expect(f.session.current!.parentId, f.latest.id);
      } finally {
        await f.close(t);
      }
    },
  );
  for (final foreign in [false, true]) {
    testWidgets(
      '${foreign ? 'foreign' : 'missing'} discussion draft parent never falls back to a default branch',
      (t) async {
        final f = _Fixture();
        await f.seed(
          (v) => DiscussionReplyDraft(
            'keep text',
            parentId: foreign ? v.foreign.id : 999,
          ).encode(),
        );
        try {
          await f.show(t);
          await waitForRealUi(
            t,
            () => find.textContaining('原讨论分支已不存在').evaluate().isNotEmpty,
          );
          expect(f.canSend(t), false);
          await t.tap(f.send);
          expect(f.sent, isEmpty);
          expect(t.widget<TextField>(f.input).controller!.text, 'keep text');
          await revealControl(t, choose(f.latest.id));
          await t.tap(choose(f.latest.id));
          await waitForRealUi(t, () => f.canSend(t));
          await f.sendAndFinish(t);
          expect(f.session.current!.parentId, f.latest.id);
        } finally {
          await f.close(t);
        }
      },
    );
  }
  testWidgets(
    'structured null parent starts a fresh discussion despite newer history',
    (t) async {
      final f = _Fixture();
      await f.seed(
        (_) => const DiscussionReplyDraft('new root question').encode(),
      );
      try {
        await f.show(t);
        await waitForRealUi(
          t,
          () =>
              find.text('新的讨论 · 仅使用原始点子').evaluate().isNotEmpty && f.canSend(t),
        );
        await f.sendAndFinish(t);
        expect(f.session.current!.parentId, isNull);
        expect(f.sent.single.where((m) => m['role'] == 'assistant'), isEmpty);
      } finally {
        await f.close(t);
      }
    },
  );
  testWidgets(
    'untouched legacy discussion text keeps exact opaque bytes and old default behavior',
    (t) async {
      final f = _Fixture();
      await f.seed(
        (_) =>
            '{"format":"bandu-summary-reply-v1","text":"literal","parent":9}',
      );
      try {
        await f.show(t);
        await waitForRealUi(t, () => f.canSend(t));
        expect(t.widget<TextField>(f.input).controller!.text, f.raw);
        expect(find.textContaining('接续回答 #${f.latest.id}'), findsOneWidget);
        await t.pumpWidget(const SizedBox.shrink());
        await drain(t, DraftIoQueue.drain(f.store));
        expect(await drain(t, IdeaRepository(f.store).draft(f.name)), f.raw);
      } finally {
        await f.close(t);
      }
    },
  );
}
