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
import 'helpers/reveal_control.dart';
import 'reading_workflow_test.dart' show settleDatabase, closeTestStore;

class _Fixture {
  final store = ReaderStore.forTest(NativeDatabase.memory());
  late final notes = IdeaRepository(store), ai = AiRepository(store);
  final vault = MemoryVault()..values['one'] = 'synthetic-only';
  final sent = <List<Map<String, String>>>[];
  late IdeaSession session;
  late int book;
  late IdeaRun root;
  late SummaryEdit edit;
  Future<void> seed() async {
    book = await store.addBook('合成银狐', '/synthetic.txt');
    await ai.saveProfile(
      const ApiProfile(
        id: 'one',
        name: '合成',
        baseUrl: 'https://example.invalid',
        model: 'offline',
        isDefault: true,
      ),
    );
    final note = await notes.add(book, '原始点子必须保留', ['假设']);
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
    root = session.current!;
    edit = await store.saveSummaryEdit(root.id, '读者保存的整理稿');
    sent.clear();
  }

  Widget page({String key = 'first'}) => MaterialApp(
    key: ValueKey(key),
    home: IdeaHistoryPage(repository: notes, session: session, bookId: book),
  );
  Future<void> close(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    await settleDatabase(tester);
    session.dispose();
    await closeTestStore(tester, store);
  }
}

void main() {
  WidgetController.hitTestWarningShouldBeFatal = true;
  for (final size in [
    const Size(393, 852),
    const Size(852, 393),
    const Size(800, 1280),
    const Size(1280, 800),
  ]) {
    testWidgets(
      'saved-summary discussion, streaming Markdown and preserved drafts fit $size',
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
        try {
          await tester.pumpWidget(f.page());
          await settleDatabase(tester);
          final choose = find.widgetWithText(TextButton, '讨论最新整理稿');
          await revealControl(tester, choose);
          await tester.tap(choose);
          await settleDatabase(tester);
          expect(find.textContaining('整理稿 #${f.edit.id}'), findsOneWidget);
          final input = find.byKey(const ValueKey('idea-question'));
          await tester.enterText(input, '请检查这份整理稿的推测');
          FocusManager.instance.primaryFocus?.unfocus();
          await tester.pump(const Duration(milliseconds: 600));
          await settleDatabase(tester);
          final draft = SummaryReplyDraft.decode(
            await f.notes.draft('summary:${f.book}'),
          );
          expect(draft.parentId, f.root.id);
          expect(draft.editId, f.edit.id);
          await tester.pumpWidget(const SizedBox.shrink());
          await settleDatabase(tester);
          await tester.pumpWidget(f.page(key: 'reopened'));
          await settleDatabase(tester);
          expect(
            tester.widget<TextField>(input).controller!.text,
            '请检查这份整理稿的推测',
          );
          expect(find.textContaining('整理稿 #${f.edit.id}'), findsOneWidget);
          final send = find.byWidgetPredicate(
            (w) => w is IconButton && w.tooltip == '发送总结追问',
          );
          expect(send.hitTestable(), findsOneWidget);
          await tester.tap(send);
          await settleDatabase(tester);
          expect(f.sent.length, 1);
          expect(jsonEncode(f.sent.single), contains('读者保存的整理稿'));
          expect(f.session.current!.parentId, f.root.id);
          expect(summaryReaderEdit(f.session.current!)!['id'], f.edit.id);
          expect((await f.notes.run(f.root.id))!.content, f.root.content);
          expect((await f.notes.list()).single.body, '原始点子必须保留');
          expect(tester.widget<TextField>(input).controller!.text, '');
          expect(
            SummaryReplyDraft.decode(await f.notes.draft('summary:${f.book}'))
                .text,
            '',
          );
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
    'failed preflight keeps the summary question and selected branch draft',
    (tester) async {
      final f = _Fixture();
      await f.seed();
      f.vault.values.clear();
      try {
        await tester.pumpWidget(f.page());
        await settleDatabase(tester);
        await tester.enterText(
          find.byKey(const ValueKey('idea-question')),
          '缺密钥也不能清空',
        );
        await tester.tap(
          find.byWidgetPredicate(
            (w) => w is IconButton && w.tooltip == '发送总结追问',
          ),
        );
        await settleDatabase(tester);
        expect(f.sent, isEmpty);
        expect((await f.notes.runs(f.book)).length, 1);
        expect(
          tester
              .widget<TextField>(find.byKey(const ValueKey('idea-question')))
              .controller!
              .text,
          '缺密钥也不能清空',
        );
        await tester.pump(const Duration(milliseconds: 600));
        await settleDatabase(tester);
        final draft = SummaryReplyDraft.decode(
          await f.notes.draft('summary:${f.book}'),
        );
        expect(draft.text, '缺密钥也不能清空');
        expect(draft.parentId, f.root.id);
        expect(tester.takeException(), isNull);
      } finally {
        await f.close(tester);
      }
    },
  );
  testWidgets(
    'a draft restores an older selected branch and refuses a missing edit until reselected',
    (tester) async {
      final f = _Fixture();
      await f.seed();
      try {
        await f.session.regenerate(f.root);
        final latest = f.session.current!;
        f.sent.clear();
        await f.notes.saveDraft(
          'summary:${f.book}',
          SummaryReplyDraft(
            '旧分支的草稿',
            parentId: f.root.id,
            editId: f.edit.id,
          ).encode(),
        );
        await tester.pumpWidget(f.page());
        await settleDatabase(tester);
        expect(find.textContaining('接续总结 #${f.root.id}'), findsOneWidget);
        await tester.pumpWidget(const SizedBox.shrink());
        await settleDatabase(tester);
        await f.store.customStatement(
          'DELETE FROM idea_summary_edits WHERE id=?',
          [f.edit.id],
        );
        await tester.pumpWidget(f.page(key: 'missing'));
        await settleDatabase(tester);
        expect(
          tester
              .widget<TextField>(find.byKey(const ValueKey('idea-question')))
              .controller!
              .text,
          '旧分支的草稿',
        );
        expect(find.textContaining('原分支或整理稿已不存在'), findsOneWidget);
        final send = tester.widget<IconButton>(
          find.byWidgetPredicate(
            (w) => w is IconButton && w.tooltip == '发送总结追问',
          ),
        );
        expect(send.onPressed, isNull);
        expect(f.sent, isEmpty);
        await tester.pumpWidget(const SizedBox.shrink());
        await settleDatabase(tester);
        final retained = SummaryReplyDraft.decode(
          await f.notes.draft('summary:${f.book}'),
        );
        expect(retained.parentId, f.root.id);
        expect(retained.editId, f.edit.id);
        await tester.pumpWidget(f.page(key: 'missing-again'));
        await settleDatabase(tester);
        expect(find.textContaining('原分支或整理稿已不存在'), findsOneWidget);
        expect(
          tester
              .widget<IconButton>(
                find.byWidgetPredicate(
                  (w) => w is IconButton && w.tooltip == '发送总结追问',
                ),
              )
              .onPressed,
          isNull,
        );
        final choose = find.descendant(
          of: find.byKey(ValueKey(latest.id)),
          matching: find.widgetWithText(TextButton, '从此回答继续'),
        );
        await revealControl(tester, choose);
        await tester.tap(choose);
        await settleDatabase(tester);
        final reselected = SummaryReplyDraft.decode(
          await f.notes.draft('summary:${f.book}'),
        );
        expect(reselected.text, '旧分支的草稿');
        expect(reselected.parentId, latest.id);
        expect(reselected.editId, isNull);
        expect(f.sent, isEmpty);
        expect((await f.notes.run(latest.id))!.parentId, isNull);
        expect(tester.takeException(), isNull);
      } finally {
        await f.close(tester);
      }
    },
  );
  testWidgets(
    'multi-unit emoji draft survives a send-limit rejection and reopening',
    (tester) async {
      final f = _Fixture();
      await f.seed();
      try {
        await tester.pumpWidget(f.page());
        await settleDatabase(tester);
        final text = '😀' * 1500;
        final input = find.byKey(const ValueKey('idea-question'));
        await tester.enterText(input, text);
        await tester.tap(
          find.byWidgetPredicate(
            (w) => w is IconButton && w.tooltip == '发送总结追问',
          ),
        );
        await settleDatabase(tester);
        expect(f.sent, isEmpty);
        expect(tester.widget<TextField>(input).controller!.text, text);
        await tester.pumpWidget(const SizedBox.shrink());
        await settleDatabase(tester);
        expect(
          SummaryReplyDraft.decode(await f.notes.draft('summary:${f.book}'))
              .text,
          text,
        );
        await tester.pumpWidget(f.page(key: 'emoji-reopened'));
        await settleDatabase(tester);
        expect(tester.widget<TextField>(input).controller!.text, text);
        expect(tester.takeException(), isNull);
      } finally {
        await f.close(tester);
      }
    },
  );
}
