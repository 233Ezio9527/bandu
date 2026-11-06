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
import 'reading_workflow_test.dart' show closeTestStore;

void main() {
  WidgetController.hitTestWarningShouldBeFatal = true;
  for (final size in [
    const Size(393, 852),
    const Size(852, 393),
    const Size(800, 1280),
    const Size(1280, 800),
  ]) {
    testWidgets(
      'cross-book selection waits for explicit owner and fits $size',
      (tester) async {
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });
        late ReaderStore store;
        late IdeaRepository notes;
        late IdeaSession session;
        late int first, second;
        var requests = 0;
        await tester.runAsync(() async {
          store = ReaderStore.forTest(NativeDatabase.memory());
          notes = IdeaRepository(store);
          final ai = AiRepository(store);
          first = await store.addBook('甲书配置', '/synthetic-a.txt');
          second = await store.addBook('乙书配置', '/synthetic-b.txt');
          await notes.add(first, '甲猜想', [], title: '甲点子');
          await notes.add(second, '乙猜想', [], title: '乙点子');
          await ai.saveProfile(
            const ApiProfile(
              id: 'offline',
              name: '离线',
              baseUrl: 'https://example.invalid',
              model: 'synthetic',
              isDefault: true,
            ),
          );
          session = IdeaSession(
            notes,
            ai,
            MemoryVault()..values['offline'] = 'synthetic-only',
            checkSource: (_, _) async {},
            scopeRevision: () => 0,
            available: () => true,
            requestFactory: () => ImmediateRequest((_) => requests++),
          );
        });
        try {
          await tester.pumpWidget(
            MaterialApp(
              home: IdeaLibraryPage(
                repository: notes,
                session: session,
                onOpen: (_) async {},
              ),
            ),
          );
          await waitForRealUi(
            tester,
            () => find.text('甲点子').evaluate().isNotEmpty,
          );
          for (final title in ['甲点子', '乙点子']) {
            final tile = find.ancestor(
              of: find.text(title),
              matching: find.byType(ListTile),
            );
            final checkbox = find.descendant(
              of: tile,
              matching: find.byType(Checkbox),
            );
            await tester.scrollUntilVisible(
              find.text(title),
              title == '乙点子' ? -80 : 80,
              scrollable: find
                  .descendant(
                    of: find.byType(CustomScrollView),
                    matching: find.byType(Scrollable),
                  )
                  .first,
            );
            await tester.pumpAndSettle();
            await tester.tap(checkbox);
            await tester.pump();
          }
          expect(find.text('已选 2 / 20'), findsOneWidget);
          await tester.scrollUntilVisible(
            find.text('AI 总结所选 · 保留原始点子'),
            -80,
            scrollable: find
                .descendant(
                  of: find.byType(CustomScrollView),
                  matching: find.byType(Scrollable),
                )
                .first,
          );
          await tester.pumpAndSettle();
          await tester.tap(find.text('AI 总结所选 · 保留原始点子'));
          await waitForRealUi(
            tester,
            () => find.text('选择模型配置与用量归属').evaluate().isNotEmpty,
          );
          expect(requests, 0);
          expect(session.busy, false);
          await tester.pumpAndSettle();
          await tester.tap(find.widgetWithText(SimpleDialogOption, '甲书配置'));
          await waitForRealUi(
            tester,
            () => session.current?.status == 'complete',
          );
          await tester.pumpAndSettle();
          expect(requests, 1);
          expect(session.current!.bookId, first);
          expect(
            summarySnapshotNotes(session.current!).map((n) => n.bookId).toSet(),
            {first, second},
          );
          expect(find.byType(IdeaHistoryPage), findsOneWidget);
          expect(tester.takeException(), isNull);
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          session.dispose();
          await closeTestStore(tester, store);
        }
      },
      variant: TargetPlatformVariant({
        TargetPlatform.windows,
        TargetPlatform.android,
      }),
    );
  }
}
