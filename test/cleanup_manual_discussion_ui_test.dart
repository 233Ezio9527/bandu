import 'dart:convert';

import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/data/cleanup_references.dart';
import 'package:bandu_reader/data/generated_cleanup.dart';
import 'package:bandu_reader/data/generated_cleanup_commit.dart';
import 'package:bandu_reader/data/reader_store.dart';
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
import 'reading_workflow_test.dart' show closeTestStore, settleDatabase;

void main() {
  WidgetController.hitTestWarningShouldBeFatal = true;
  for (final size in [const Size(393, 852), const Size(852, 393)]) {
    testWidgets(
      'a reader edit can start a new strict discussion from a folded removed summary at $size',
      (tester) async {
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });
        final store = ReaderStore.forTest(NativeDatabase.memory());
        final ai = AiRepository(store), notes = IdeaRepository(store);
        final sent = <List<Map<String, String>>>[];
        final book = await store.addBook('合成银狐', '/synthetic.txt');
        await ai.saveProfile(
          const ApiProfile(
            id: 'offline',
            name: '离线',
            baseUrl: 'https://example.invalid',
            model: 'synthetic',
            isDefault: true,
          ),
        );
        await ai.saveSettings(
          book,
          const CompanionSettings(profileId: 'offline', strict: false),
        );
        final note = await notes.add(book, '原始点子必须保留', []);
        final session = IdeaSession(
          notes,
          ai,
          MemoryVault()..values['offline'] = 'synthetic-only',
          checkSource: (_, _) async {},
          scopeRevision: () => 0,
          available: () => true,
          requestFactory: () => ImmediateRequest(sent.add),
        );
        try {
          await session.summarize(book, [note.id]);
          final original = session.current!;
          final edit = await store.saveSummaryEdit(original.id, '我的独立整理稿');
          final cleanup = GeneratedCleanup(store);
          final preview = await CleanupReferenceScanner(cleanup)
              .scan([await cleanup.inspect(book, 'idea_run', original.id)]);
          await GeneratedCleanupCommitter(
            cleanup,
            available: () => true,
          ).commit(preview);
          await ai.saveSettings(
            book,
            const CompanionSettings(profileId: 'offline', strict: true),
          );
          sent.clear();
          await tester.pumpWidget(
            MaterialApp(
              home: IdeaHistoryPage(
                repository: notes,
                session: session,
                bookId: book,
              ),
            ),
          );
          final choose = find.widgetWithText(TextButton, '讨论最新整理稿');
          await waitForRealUi(
            tester,
            () =>
                choose.evaluate().isNotEmpty &&
                tester.widget<TextButton>(choose).onPressed != null,
          );
          await revealControl(tester, choose);
          await tester.tap(choose);
          await waitForRealUi(
            tester,
            () => find.textContaining('整理稿 #${edit.id}').evaluate().isNotEmpty,
          );
          final input = find.byKey(const ValueKey('idea-question'));
          await tester.enterText(input, '请讨论这份稿子');
          FocusManager.instance.primaryFocus?.unfocus();
          final send = find.byWidgetPredicate(
            (widget) => widget is IconButton && widget.tooltip == '发送总结追问',
          );
          await waitForRealUi(
            tester,
            () => tester.widget<IconButton>(send).onPressed != null,
          );
          await tester.tap(send);
          await waitForRealUi(tester, () => sent.length == 1 && !session.busy);
          final child = session.current!;
          final snapshot = jsonDecode(child.snapshot) as Map;
          expect(snapshot['readerEditOnly'], true);
          expect(snapshot['context'], isEmpty);
          expect(jsonEncode(sent.single), contains(edit.body));
          expect(jsonEncode(sent.single), isNot(contains(original.content)));
          expect(CompanionSettings.decode(child.settings).strict, true);
          await settleDatabase(tester);
          expect(tester.takeException(), isNull);
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          await settleDatabase(tester);
          session.dispose();
          await closeTestStore(tester, store);
        }
      },
    );
  }
}
