import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/ideas/attachment.dart';
import 'package:bandu_reader/ideas/attachment_access.dart';
import 'package:bandu_reader/ideas/repository.dart';
import 'package:bandu_reader/ideas/revision_context.dart';
import 'package:bandu_reader/ui/ai_markdown.dart';
import 'package:bandu_reader/ui/idea_context_editor.dart';
import 'package:bandu_reader/ui/idea_editor.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'helpers/real_ui_wait.dart';
import 'helpers/reveal_control.dart';
import 'reading_workflow_test.dart' show closeTestStore;

void main() {
  WidgetController.hitTestWarningShouldBeFatal = true;
  for (final size in [
    const Size(393, 852),
    const Size(852, 393),
    const Size(800, 1280),
    const Size(1280, 800),
  ]) {
    testWidgets('context removal saves a recoverable snapshot at $size', (
      tester,
    ) async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });
      late ReaderStore store;
      late IdeaRepository notes;
      late Idea note;
      late IdeaAttachment raw, interpretation;
      late IdeaAttachmentAccess access;
      await tester.runAsync(() async {
        store = ReaderStore.forTest(NativeDatabase.memory());
        notes = IdeaRepository(store);
        final ai = AiRepository(store);
        final book = await store.addBook('合成书', '/synthetic.txt');
        await store.addBlocks(book, [const TextBlock(0, 0, '银狐在桥边看着月亮。')]);
        final source = await store.selection(book, 0, 5);
        final stamp = (await store.filterPolicy(book)).version;
        raw = IdeaAttachment.original(source, filterVersion: stamp);
        const profile = ApiProfile(
          id: 'offline',
          name: '离线',
          baseUrl: 'https://example.invalid',
          model: 'synthetic',
          isDefault: true,
        );
        final origin = await ai.create(
          source,
          profile,
          const CompanionSettings(),
        );
        await ai.save(
          origin.update(content: '**可能**是守桥人。', status: 'complete'),
        );
        interpretation = IdeaAttachment.ai(
          origin,
          '**可能**是守桥人。',
          filterVersion: stamp,
        );
        note = await notes.add(
          book,
          '这是我自己的猜测',
          [],
          attachments: [raw, interpretation],
        );
        access = IdeaAttachmentAccess(ai, checkSource: (_, _) async {});
      });
      try {
        await tester.pumpWidget(
          MaterialApp(
            home: Builder(
              builder: (context) => Scaffold(
                body: TextButton(
                  onPressed: () => Navigator.push<void>(
                    context,
                    MaterialPageRoute(
                      builder: (_) => IdeaEditorPage(
                        repository: notes,
                        idea: note,
                        contextAccess: access,
                      ),
                    ),
                  ),
                  child: const Text('打开编辑'),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('打开编辑'));
        await waitForRealUi(
          tester,
          () => find.byType(IdeaEditorPage).evaluate().isNotEmpty,
        );
        await tester.pumpAndSettle();
        final card = find.byKey(ValueKey('idea-context-${interpretation.key}'));
        await revealControl(tester, card);
        await waitForRealUi(
          tester,
          () => find
              .descendant(of: card, matching: find.byType(AiMarkdown))
              .evaluate()
              .isNotEmpty,
        );
        expect(
          find.descendant(
            of: find.byKey(ValueKey('idea-context-${raw.key}')),
            matching: find.byType(AiMarkdown),
          ),
          findsNothing,
        );
        await tester.tap(
          find.descendant(of: card, matching: find.byTooltip('移除这项上下文')),
        );
        await tester.pump();
        expect(card, findsNothing);
        final save = find.widgetWithText(FilledButton, '保存修改');
        await revealControl(tester, save);
        await tester.tap(save);
        await waitForRealUi(
          tester,
          () => find.text('打开编辑').evaluate().isNotEmpty,
        );
        await tester.runAsync(() async {
          expect((await notes.byId(note.id))!.attachments.single.key, raw.key);
          final revision = IdeaRevisionContext.decode(
            (await notes.revisions(note.id)).single['context'],
            bookId: note.bookId,
          )!;
          expect(revision.attachments.map((a) => a.key), [
            raw.key,
            interpretation.key,
          ]);
          expect((await store.usageTotals()).attempts, 0);
        });
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await closeTestStore(tester, store);
      }
    });
  }

  testWidgets('local reveal refolds on scope revision and background', (
    tester,
  ) async {
    late ReaderStore store;
    late IdeaAttachment item;
    late IdeaAttachmentAccess access;
    var allowed = false, revision = 0;
    await tester.runAsync(() async {
      store = ReaderStore.forTest(NativeDatabase.memory());
      final ai = AiRepository(store),
          book = await store.addBook('合成书', '/synthetic.txt');
      await store.addBlocks(book, [const TextBlock(0, 0, '尚未读到的原文')]);
      item = IdeaAttachment.original(
        await store.selection(book, 0, 7),
        filterVersion: (await store.filterPolicy(book)).version,
      );
      access = IdeaAttachmentAccess(
        ai,
        checkSource: (_, _) async {
          if (!allowed) throw StateError('范围外');
        },
        scopeRevision: () => revision,
      );
    });
    try {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: IdeaContextEditor(
                bookId: item.bookId,
                access: access,
                attachments: [item],
              ),
            ),
          ),
        ),
      );
      final reveal = find.text('查看旧片段 · 仅本地查看');
      await waitForRealUi(tester, () => reveal.evaluate().isNotEmpty);
      expect(find.text(item.text), findsNothing);
      await tester.tap(reveal);
      await tester.pump();
      expect(find.text(item.text), findsOneWidget);
      await tester.runAsync(() async {
        await expectLater(
          access.check(item, const CompanionSettings()),
          throwsStateError,
        );
      });
      revision++;
      await tester.pump(const Duration(milliseconds: 350));
      await waitForRealUi(tester, () => reveal.evaluate().isNotEmpty);
      expect(find.text(item.text), findsNothing);
      allowed = true;
      revision++;
      await tester.pump(const Duration(milliseconds: 350));
      await waitForRealUi(
        tester,
        () => find.text(item.text).evaluate().isNotEmpty,
      );
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await tester.pump();
      expect(find.text(item.text), findsNothing);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      allowed = false;
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await waitForRealUi(tester, () => reveal.evaluate().isNotEmpty);
      expect(find.text(item.text), findsNothing);
      await tester.runAsync(
        () async => expect((await store.usageTotals()).attempts, 0),
      );
      expect(tester.takeException(), isNull);
    } finally {
      if (tester.binding.lifecycleState == AppLifecycleState.paused) {
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      }
      if (tester.binding.lifecycleState == AppLifecycleState.hidden) {
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.inactive,
        );
      }
      if (tester.binding.lifecycleState == AppLifecycleState.inactive) {
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
      }
      await tester.pumpWidget(const SizedBox.shrink());
      await closeTestStore(tester, store);
    }
  });
}
