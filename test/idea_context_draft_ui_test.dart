import 'dart:convert';

import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/ideas/attachment.dart';
import 'package:bandu_reader/ideas/attachment_access.dart';
import 'package:bandu_reader/ideas/repository.dart';
import 'package:bandu_reader/ui/idea_library.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'helpers/real_ui_wait.dart';
import 'helpers/reveal_control.dart';
import 'reading_workflow_test.dart' show closeTestStore, settleDatabase;

void main() {
  WidgetController.hitTestWarningShouldBeFatal = true;
  for (final size in [const Size(393, 852), const Size(852, 393)]) {
    testWidgets(
      'draft merges incoming context once, persists removal and clears after save at $size',
      (tester) async {
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });
        late ReaderStore store;
        late IdeaRepository notes;
        late IdeaAttachment old, incoming;
        late IdeaAttachmentAccess access;
        late int book;
        await tester.runAsync(() async {
          store = ReaderStore.forTest(NativeDatabase.memory());
          notes = IdeaRepository(store);
          book = await store.addBook('合成书', '/synthetic.txt');
          await store.addBlocks(book, [const TextBlock(0, 0, '0123456789')]);
          final stamp = (await store.filterPolicy(book)).version;
          old = IdeaAttachment.original(
            await store.selection(book, 0, 3),
            filterVersion: stamp,
          );
          incoming = IdeaAttachment.original(
            await store.selection(book, 4, 7),
            filterVersion: stamp,
          );
          await notes.saveDraft(
            'new:$book:0',
            jsonEncode({
              'title': '旧草稿',
              'body': '未完成的想法',
              'tags': '动物',
              'context': {
                'explanation': null,
                'excerpt': '',
                'attachments': [old.toJson()],
              },
            }),
          );
          access = IdeaAttachmentAccess(
            AiRepository(store),
            checkSource: (_, _) async {},
          );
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
                        builder: (_) => IdeaComposePage(
                          repository: notes,
                          bookId: book,
                          bookTitle: '合成书',
                          contextAccess: access,
                          initialAttachments: [incoming],
                        ),
                      ),
                    ),
                    child: const Text('新建点子'),
                  ),
                ),
              ),
            ),
          );
          Future<void> open(String expectedBody) async {
            await tester.tap(find.text('新建点子'));
            await waitForRealUi(
              tester,
              () =>
                  find
                      .byKey(const ValueKey('idea-body'))
                      .evaluate()
                      .isNotEmpty &&
                  tester
                          .widget<TextField>(
                            find.byKey(const ValueKey('idea-body')),
                          )
                          .controller!
                          .text ==
                      expectedBody,
            );
            await tester.pumpAndSettle();
          }

          await open('未完成的想法');
          expect(
            tester
                .widget<TextField>(find.byKey(const ValueKey('idea-body')))
                .controller!
                .text,
            '未完成的想法',
          );
          final oldCard = find.byKey(ValueKey('idea-context-${old.key}'));
          await revealControl(tester, oldCard);
          await tester.tap(
            find.descendant(of: oldCard, matching: find.byTooltip('移除这项上下文')),
          );
          await tester.pump();
          final body = find.byKey(const ValueKey('idea-body'));
          await tester.scrollUntilVisible(
            body,
            -100,
            scrollable: find.byType(Scrollable).first,
          );
          await tester.enterText(body, '继续完善的想法');
          FocusManager.instance.primaryFocus?.unfocus();
          await tester.pump(const Duration(milliseconds: 650));
          await settleDatabase(tester);
          await tester.pageBack();
          await waitForRealUi(
            tester,
            () => find.text('新建点子').evaluate().isNotEmpty,
          );
          await tester.pumpAndSettle();
          await tester.runAsync(() async {
            final saved = jsonDecode(await notes.draft('new:$book:0'));
            expect(saved['body'], '继续完善的想法');
            expect(saved['context']['attachments'].single['key'], incoming.key);
          });
          await open('继续完善的想法');
          final incomingCard = find.byKey(
            ValueKey('idea-context-${incoming.key}'),
          );
          await revealControl(tester, incomingCard);
          expect(oldCard, findsNothing);
          expect(incomingCard, findsOneWidget);
          final save = find.text('仅保存');
          await revealControl(tester, save);
          await tester.tap(save);
          await waitForRealUi(
            tester,
            () => find.text('新建点子').evaluate().isNotEmpty,
          );
          await tester.pump(const Duration(seconds: 1));
          await settleDatabase(tester);
          await tester.runAsync(() async {
            final note = (await notes.list()).single;
            expect(note.body, '继续完善的想法');
            expect(note.attachments.single.key, incoming.key);
            expect(await notes.draft('new:$book:0'), '');
            expect((await store.usageTotals()).attempts, 0);
          });
          expect(tester.takeException(), isNull);
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          await closeTestStore(tester, store);
        }
      },
    );
  }
}
