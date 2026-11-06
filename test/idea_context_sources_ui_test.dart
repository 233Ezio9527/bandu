import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/ideas/attachment.dart';
import 'package:bandu_reader/ideas/attachment_access.dart';
import 'package:bandu_reader/ui/idea_context_editor.dart';
import 'package:bandu_reader/ui/idea_context_picker.dart';
import 'package:bandu_reader/ui/idea_label.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'helpers/real_ui_wait.dart';
import 'reading_workflow_test.dart' show closeTestStore;

void main() {
  WidgetController.hitTestWarningShouldBeFatal = true;
  for (final kind in ['original', 'ai']) {
    testWidgets(
      'context picker captures $kind without editing or paid actions',
      (tester) async {
        late ReaderStore store;
        late IdeaAttachmentAccess access;
        late int book;
        IdeaAttachment? captured;
        await tester.runAsync(() async {
          store = ReaderStore.forTest(NativeDatabase.memory());
          final ai = AiRepository(store);
          book = await store.addBook('合成书', '/synthetic.txt');
          await store.addBlocks(book, [const TextBlock(0, 0, '银狐在桥边。')]);
          final source = await store.selection(book, 0, 5);
          await store.addReadingMark(source, kind: 'bookmark');
          const profile = ApiProfile(
            id: 'offline',
            name: '离线',
            baseUrl: 'https://example.invalid',
            model: 'synthetic',
          );
          final origin = await ai.create(
            source,
            profile,
            const CompanionSettings(),
          );
          await ai.save(
            origin.update(content: '**可能**在等人。', status: 'complete'),
          );
          access = IdeaAttachmentAccess(ai, checkSource: (_, _) async {});
        });
        try {
          await tester.pumpWidget(
            MaterialApp(
              home: Builder(
                builder: (context) => Scaffold(
                  body: TextButton(
                    onPressed: () async {
                      captured = await pickIdeaContext(
                        context,
                        bookId: book,
                        access: access,
                      );
                    },
                    child: const Text('附带上下文'),
                  ),
                ),
              ),
            ),
          );
          await tester.tap(find.text('附带上下文'));
          await tester.pumpAndSettle();
          await tester.tap(
            find.text(kind == 'original' ? '从本书阅读标记附带原文' : '从本书解释历史选取 AI 片段'),
          );
          if (kind == 'original') {
            await waitForRealUi(
              tester,
              () => find.text('附带这段原文').evaluate().isNotEmpty,
            );
            expect(find.byTooltip('删除标记'), findsNothing);
            expect(find.text('编辑笔记'), findsNothing);
            await tester.pumpAndSettle();
            await tester.tap(find.text('附带这段原文'));
          } else {
            await waitForRealUi(
              tester,
              () => find.byType(ExpansionTile).evaluate().isNotEmpty,
            );
            await tester.tap(find.byType(ExpansionTile));
            await tester.pumpAndSettle();
            await waitForRealUi(
              tester,
              () => find.byType(IdeaLabel).evaluate().isNotEmpty,
            );
            expect(find.text('重新生成 · 保留此版本'), findsNothing);
            expect(find.text('追问 / 继续讨论'), findsNothing);
            await tester.pumpAndSettle();
            await tester.tap(find.byType(IdeaLabel));
          }
          await waitForRealUi(tester, () => captured != null);
          expect(captured!.kind, kind);
          expect(captured!.bookId, book);
          expect(captured!.text, kind == 'original' ? '银狐在桥边' : '**可能**在等人。');
          await tester.runAsync(() async {
            expect((await store.usageTotals()).attempts, 0);
            expect(await store.readingMarks(book), hasLength(1));
          });
          expect(tester.takeException(), isNull);
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          await closeTestStore(tester, store);
        }
      },
    );
  }

  testWidgets('source details list provenance and recheck before navigating', (
    tester,
  ) async {
    late ReaderStore store;
    late IdeaAttachmentAccess access;
    late IdeaAttachment item;
    var allowed = true, revision = 0;
    final navigated = <SourceSelection>[];
    await tester.runAsync(() async {
      store = ReaderStore.forTest(NativeDatabase.memory());
      final ai = AiRepository(store),
          book = await store.addBook('合成书', '/synthetic.txt');
      await store.addBlocks(book, [const TextBlock(0, 0, '0123456789')]);
      final source = await store.selection(book, 0, 3),
          previous = await store.selection(book, 5, 8);
      const profile = ApiProfile(
        id: 'offline',
        name: '离线',
        baseUrl: 'https://example.invalid',
        model: 'synthetic',
      );
      final origin = await ai.create(
        source,
        profile,
        const CompanionSettings(),
      );
      final saved = origin.update(
        content: '只是推测',
        status: 'complete',
        recallSources: [previous],
      );
      await ai.save(saved);
      item = IdeaAttachment.ai(
        saved,
        saved.content,
        filterVersion: (await store.filterPolicy(book)).version,
      );
      access = IdeaAttachmentAccess(
        ai,
        checkSource: (_, _) async {
          if (!allowed) throw StateError('出处当前不允许');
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
                onSource: (source) async => navigated.add(source),
              ),
            ),
          ),
        ),
      );
      await waitForRealUi(
        tester,
        () => find.text(item.text).evaluate().isNotEmpty,
      );
      await tester.tap(find.text('查看出处'));
      await waitForRealUi(
        tester,
        () => find.text('上下文出处').evaluate().isNotEmpty,
      );
      await tester.pumpAndSettle();
      expect(find.text('出处 2 · 原文位置 5–8'), findsOneWidget);
      allowed = false;
      revision++;
      await tester.tap(find.text('回到原文').first);
      await waitForRealUi(
        tester,
        () => find.text('出处当前不允许').evaluate().isNotEmpty,
      );
      expect(navigated, isEmpty);
      allowed = true;
      revision++;
      await tester.pump(const Duration(milliseconds: 350));
      await tester.tap(find.text('回到原文').first);
      await waitForRealUi(tester, () => navigated.isNotEmpty);
      expect(navigated.single.text, '012');
      await tester.runAsync(
        () async => expect((await store.usageTotals()).attempts, 0),
      );
      expect(tester.takeException(), isNull);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      await closeTestStore(tester, store);
    }
  });
}
