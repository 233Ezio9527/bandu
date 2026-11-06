import 'dart:async';
import 'dart:convert';

import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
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
import 'reading_workflow_test.dart' show settleDatabase, closeTestStore;

class _PendingDrafts extends IdeaRepository {
  _PendingDrafts(super.store);
  Completer<void>? nextRead;
  final started = Completer<void>();
  @override
  Future<String> draft(String name) async {
    final gate = nextRead;
    nextRead = null;
    if (gate != null) {
      started.complete();
      await gate.future;
    }
    return super.draft(name);
  }
}

class _Fixture {
  final store = ReaderStore.forTest(NativeDatabase.memory());
  late final notes = _PendingDrafts(store), ai = AiRepository(store);
  final vault = MemoryVault()..values['one'] = 'synthetic-only';
  final sent = <List<Map<String, String>>>[];
  final gate = Completer<void>();
  late IdeaSession session;
  late int book;
  late IdeaRun original, latest;
  late SummaryEdit edit;
  Future<void> seed() async {
    book = await store.addBook('离线分支验证', '/synthetic.txt');
    await ai.saveProfile(
      const ApiProfile(
        id: 'one',
        name: '离线配置',
        baseUrl: 'https://example.invalid',
        model: 'offline',
        isDefault: true,
      ),
    );
    final note = await notes.add(book, '原始假设必须保留', ['合成']);
    session = IdeaSession(
      notes,
      ai,
      vault,
      checkSource: (_, _) async {},
      scopeRevision: () => 0,
      available: () => true,
      requestFactory: () => ImmediateRequest(sent.add),
    );
    await session.summarize(book, [note.id]);
    original = session.current!;
    edit = await store.saveSummaryEdit(original.id, '草稿原分支的整理稿');
    await session.regenerate(original);
    latest = session.current!;
    await notes.saveDraft(
      'summary:$book',
      SummaryReplyDraft(
        '原分支的旧追问',
        parentId: original.id,
        editId: edit.id,
      ).encode(),
    );
    sent.clear();
    notes.nextRead = gate;
  }

  Finder get input => find.byKey(const ValueKey('idea-question'));
  Finder get send =>
      find.byWidgetPredicate((w) => w is IconButton && w.tooltip == '发送总结追问');
  Finder choose(int id) => find.descendant(
    of: find.byKey(ValueKey(id)),
    matching: find.widgetWithText(TextButton, '从此回答继续'),
  );
  bool canSend(WidgetTester tester) =>
      tester.widget<IconButton>(send).onPressed != null;
  Widget page() => MaterialApp(
    home: IdeaHistoryPage(repository: notes, session: session, bookId: book),
  );
  Future<void> showReadyHistory(WidgetTester tester) async {
    await tester.pumpWidget(page());
    await waitForRealUi(
      tester,
      () =>
          notes.started.isCompleted &&
          choose(latest.id).evaluate().isNotEmpty &&
          tester.widget<TextButton>(choose(latest.id)).onPressed != null,
      reason: 'Default history branch must pass production source checks',
    );
    expect(find.textContaining('接续总结 #${latest.id}'), findsOneWidget);
    expect(sent, isEmpty);
  }

  Future<void> close(WidgetTester tester) async {
    if (!gate.isCompleted) gate.complete();
    await tester.pumpWidget(const SizedBox.shrink());
    await settleDatabase(tester);
    session.dispose();
    await closeTestStore(tester, store);
  }
}

void main() {
  WidgetController.hitTestWarningShouldBeFatal = true;
  testWidgets(
    'summary send waits for a pending draft branch then dispatches only its original edit',
    (tester) async {
      final f = _Fixture();
      await f.seed();
      try {
        await f.showReadyHistory(tester);
        final before = (await f.store.usageTotals()).attempts;
        await tester.enterText(f.input, '等待恢复期间的新追问');
        expect(tester.widget<TextField>(f.input).enabled, isNot(false));
        FocusManager.instance.primaryFocus?.unfocus();
        await tester.tap(f.send);
        await settleDatabase(tester);
        expect(
          f.sent,
          isEmpty,
          reason:
              'Pending restoration must not dispatch the default branch #${f.latest.id}; '
              'actual dispatched parent: ${f.session.current?.parentId}',
        );
        expect(f.canSend(tester), isFalse);
        expect((await f.store.usageTotals()).attempts, before);
        f.gate.complete();
        await waitForRealUi(
          tester,
          () =>
              find.textContaining('整理稿 #${f.edit.id}').evaluate().isNotEmpty &&
              f.canSend(tester),
        );
        expect(
          tester.widget<TextField>(f.input).controller!.text,
          '等待恢复期间的新追问',
        );
        await tester.tap(f.send);
        await settleDatabase(tester);
        expect(f.sent, hasLength(1));
        expect(f.session.current!.parentId, f.original.id);
        expect(summaryReaderEdit(f.session.current!)!['id'], f.edit.id);
        expect(jsonEncode(f.sent.single), contains('草稿原分支的整理稿'));
        expect(tester.takeException(), isNull);
      } finally {
        await f.close(tester);
      }
    },
  );

  testWidgets(
    'failed summary draft restoration blocks the default branch until explicit reselection',
    (tester) async {
      final f = _Fixture();
      await f.seed();
      try {
        await f.showReadyHistory(tester);
        final before = (await f.store.usageTotals()).attempts;
        await tester.enterText(f.input, '读取失败仍保留的新追问');
        FocusManager.instance.primaryFocus?.unfocus();
        f.gate.completeError(
          StateError('Synthetic summary draft read failure'),
        );
        await waitForRealUi(
          tester,
          () => find.text('草稿读取失败').evaluate().isNotEmpty,
        );
        await tester.tap(f.send);
        await settleDatabase(tester);
        expect(f.sent, isEmpty);
        expect(f.canSend(tester), isFalse);
        expect((await f.store.usageTotals()).attempts, before);
        final choose = f.choose(f.latest.id);
        await revealControl(tester, choose);
        await tester.tap(choose);
        await waitForRealUi(tester, () => f.canSend(tester));
        await revealControl(tester, f.send);
        await tester.tap(f.send);
        await settleDatabase(tester);
        expect(f.sent, hasLength(1));
        expect(f.session.current!.parentId, f.latest.id);
        expect(summaryReaderEdit(f.session.current!), isNull);
        expect(jsonEncode(f.sent.single), contains('读取失败仍保留的新追问'));
        expect(tester.takeException(), isNull);
      } finally {
        await f.close(tester);
      }
    },
  );
}
