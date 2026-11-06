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
import 'idea_discussion_draft_branch_repro_test.dart' show drain;
import 'reading_workflow_test.dart' show closeTestStore, settleDatabase;

void main() {
  WidgetController.hitTestWarningShouldBeFatal = true;
  for (final missingEdit in [false, true]) {
    testWidgets(
      'summary draft missing ${missingEdit ? 'edit' : 'parent'} stays unavailable after its numeric ID is reused',
      (t) async {
        final store = ReaderStore.forTest(NativeDatabase.memory());
        final notes = IdeaRepository(store), ai = AiRepository(store);
        final sent = <List<Map<String, String>>>[];
        final session = IdeaSession(
          notes,
          ai,
          MemoryVault()..values['one'] = 'synthetic-only',
          checkSource: (_, _) async {},
          scopeRevision: () => 0,
          available: () => true,
          requestFactory: () => ImmediateRequest(sent.add),
        );
        final send = find.byWidgetPredicate(
          (w) => w is IconButton && w.tooltip == '发送总结追问',
        );
        try {
          final book = await store.addBook('真实旧草稿ID复用验证', '/synthetic.txt');
          await ai.saveProfile(
            const ApiProfile(
              id: 'one',
              name: 'offline',
              baseUrl: 'https://example.invalid',
              model: 'offline',
              isDefault: true,
            ),
          );
          final note = await notes.add(book, '原始点子', []);
          await session.summarize(book, [note.id]);
          final original = session.current!;
          if (missingEdit) {
            await store.saveSummaryEdit(original.id, 'original edit1');
          }
          final raw = SummaryReplyDraft(
            '旧草稿必须保留，不能借新记录',
            parentId: missingEdit ? original.id : original.id + 1,
            editId: missingEdit ? 2 : null,
          ).encode();
          await notes.saveDraft('summary:$book', raw);
          Widget page() => MaterialApp(
            home: IdeaHistoryPage(
              repository: notes,
              session: session,
              bookId: book,
            ),
          );
          await t.pumpWidget(page());
          await waitForRealUi(
            t,
            () => find.textContaining('草稿保留；原分支或整理稿已不存在').evaluate().isNotEmpty,
          );
          expect(t.widget<IconButton>(send).onPressed, isNull);
          await t.pumpWidget(const SizedBox.shrink());
          await drain(t, DraftIoQueue.drain(store));
          final retained = SummaryReplyDraft.decode(
            await drain(t, notes.draft('summary:$book')),
          );
          expect(retained.text, '旧草稿必须保留，不能借新记录');
          if (missingEdit) {
            final replacement = await store.saveSummaryEdit(
              original.id,
              'unrelated future edit2',
            );
            expect(replacement.id, 2);
          } else {
            await session.regenerate(original);
            expect(session.current!.id, retained.parentId);
          }
          sent.clear();
          final before = (await store.usageTotals()).attempts;
          await t.pumpWidget(page());
          await waitForRealUi(
            t,
            () =>
                t
                    .widget<TextField>(
                      find.byKey(const ValueKey('idea-question')),
                    )
                    .controller!
                    .text ==
                retained.text,
          );
          await t.pump();
          await t.tap(send);
          await settleDatabase(t);
          await waitForRealUi(t, () => !session.busy);
          final saved = SummaryReplyDraft.decode(
            await drain(t, notes.draft('summary:$book')),
          );
          expect(
            {
              'calls': sent.length,
              'newUsage': (await store.usageTotals()).attempts - before,
              'retainedDraftText': saved.text,
            },
            {'calls': 0, 'newUsage': 0, 'retainedDraftText': '旧草稿必须保留，不能借新记录'},
          );
        } finally {
          await t.pumpWidget(const SizedBox.shrink());
          session.dispose();
          await closeTestStore(t, store);
        }
      },
    );
  }
}
