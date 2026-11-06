import 'dart:async';

import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/core/draft_write_queue.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/ideas/repository.dart';
import 'package:bandu_reader/ideas/session.dart';
import 'package:bandu_reader/ideas/summary_context.dart';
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

class _Notes extends IdeaRepository {
  _Notes(super.store);
  Completer<String>? pending;
  @override
  Future<String> draft(String name) {
    final gate = pending;
    pending = null;
    return gate?.future ?? super.draft(name);
  }
}

class _Fixture {
  final store = ReaderStore.forTest(NativeDatabase.memory());
  late final notes = _Notes(store), ai = AiRepository(store);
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
  late IdeaRun old, latest;
  late SummaryEdit edit;
  String raw = '';
  Completer<String>? gate;
  Finder get input => find.byKey(const ValueKey('idea-question'));
  Finder get send =>
      find.byWidgetPredicate((w) => w is IconButton && w.tooltip == '发送总结追问');
  bool canSend(WidgetTester t) => t.widget<IconButton>(send).onPressed != null;
  String get name => 'summary:$book';
  Future<void> seed({bool held = false}) async {
    book = await store.addBook('summary identity flows', '/synthetic.txt');
    await ai.saveProfile(
      const ApiProfile(
        id: 'one',
        name: 'offline',
        baseUrl: 'https://example.invalid',
        model: 'offline',
        isDefault: true,
      ),
    );
    final note = await notes.add(book, 'original personal idea', []);
    await session.summarize(book, [note.id]);
    old = session.current!;
    edit = await store.saveSummaryEdit(
      old.id,
      'reader edit for original branch',
    );
    await session.regenerate(old);
    latest = session.current!;
    raw = SummaryReplyDraft(
      'question composed before loading',
      parentId: old.id,
      editId: edit.id,
    ).encode();
    await notes.saveDraft(name, raw);
    sent.clear();
    if (held) {
      gate = Completer<String>();
      notes.pending = gate;
    }
  }

  Widget page() => MaterialApp(
    home: IdeaHistoryPage(repository: notes, session: session, bookId: book),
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
    'selection-only change while summary draft is pending retains old text and the newly selected branch',
    (t) async {
      final f = _Fixture();
      await f.seed(held: true);
      try {
        await t.pumpWidget(f.page());
        await waitForRealUi(
          t,
          () =>
              choose(f.latest.id).evaluate().isNotEmpty &&
              t.widget<TextButton>(choose(f.latest.id)).onPressed != null,
        );
        expect(t.widget<TextField>(f.input).controller!.text, isEmpty);
        await revealControl(t, choose(f.latest.id));
        await t.tap(choose(f.latest.id));
        await t.pumpWidget(const SizedBox.shrink());
        f.gate!.complete(f.raw);
        await drain(t, DraftIoQueue.drain(f.store));
        final saved = SummaryReplyDraft.decode(
          await drain(t, IdeaRepository(f.store).draft(f.name)),
        );
        expect(saved.text, 'question composed before loading');
        expect(saved.parentId, f.latest.id);
        expect(saved.editId, isNull);
        expect(saved.identity.parentCreated, f.latest.created);
        expect(saved.identity.unavailable, false);
        expect(f.sent, isEmpty);
      } finally {
        await f.close(t);
      }
    },
  );
  testWidgets(
    'legitimate reader-edit summary follow-up advances its identity for the next child draft and reopen',
    (t) async {
      final f = _Fixture();
      await f.seed();
      try {
        await t.pumpWidget(f.page());
        await waitForRealUi(
          t,
          () =>
              find.textContaining('整理稿 #${f.edit.id}').evaluate().isNotEmpty &&
              f.canSend(t),
        );
        await f.sendAndFinish(t);
        final child = f.session.current!;
        expect(child.parentId, f.old.id);
        expect(summaryReaderEdit(child)!['id'], f.edit.id);
        await t.enterText(f.input, 'next question follows this new child');
        await t.pumpWidget(const SizedBox.shrink());
        await drain(t, DraftIoQueue.drain(f.store));
        final saved = SummaryReplyDraft.decode(
          await drain(t, IdeaRepository(f.store).draft(f.name)),
        );
        expect(saved.parentId, child.id);
        expect(saved.identity.parentCreated, child.created);
        expect(saved.editId, isNull);
        expect(saved.identity.editCreated, isNull);
        expect(saved.identity.unavailable, false);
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
}
