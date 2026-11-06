import 'dart:io';

import 'package:bandu_reader/ai/chat_client.dart';
import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/main.dart';
import 'package:bandu_reader/ui/continuous_reader.dart';
import 'package:bandu_reader/ui/epub_surface.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'ai_repository_test.dart' show MemoryVault;
import 'conversation_test.dart' show ControlledRequest;
import 'helpers/real_ui_wait.dart';
import 'reading_workflow_test.dart' show settleDatabase, closeTestStore;

void main() {
  WidgetController.hitTestWarningShouldBeFatal = true;
  for (final platform in [TargetPlatform.android, TargetPlatform.windows]) {
    testWidgets(
      'actual companion stream follows, pauses on upscroll and offers visible latest without moving the reader / $platform',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(1280, 800));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        final store = ReaderStore.forTest(NativeDatabase.memory());
        final request = ControlledRequest();
        final ai = AiRepository(store);
        final book = await store.addBook('输出跟随样本', '/synthetic.txt');
        await store.addBlocks(book, [TextBlock(0, 0, '银狐在桥边等候旅人。\n' * 100)]);
        await store.setState(book, 'ready');
        await ai.saveProfile(
          const ApiProfile(
            id: 'offline',
            name: '离线',
            baseUrl: 'https://example.invalid',
            model: 'synthetic',
            isDefault: true,
          ),
        );
        try {
          await tester.pumpWidget(
            BanduApp(
              store: store,
              library: Directory.systemTemp,
              platform: platform,
              vault: MemoryVault()..values['offline'] = 'synthetic',
              requestFactory: () => request,
            ),
          );
          await settleDatabase(tester);
          await tester.tap(find.text('输出跟随样本'));
          await waitForRealUi(
            tester,
            () =>
                find.byType(EpubSurface).evaluate().isNotEmpty &&
                find
                    .byKey(const ValueKey('explain-visible'))
                    .hitTestable()
                    .evaluate()
                    .isNotEmpty,
          );
          final readerState = tester.state(find.byType(ContinuousReader));
          final position = (await tester.runAsync(
            () => store.readingState(book),
          ))!.offset;
          await tester.tap(find.byKey(const ValueKey('explain-visible')));
          await waitForRealUi(
            tester,
            () => find.text('正在等待接口返回…').evaluate().isNotEmpty,
          );
          final initialOutput = List.generate(
            20,
            (i) => '第 $i 段：银狐可能在等待熟悉的人。',
          ).join('\n\n');
          request.events.add(ChatEvent(text: initialOutput));
          await settleDatabase(tester);
          final panel = find
              .descendant(
                of: find.byKey(const ValueKey('companion-panel-region')),
                matching: find.byType(SingleChildScrollView),
              )
              .first;
          final controller = tester
              .widget<SingleChildScrollView>(panel)
              .controller!;
          expect(controller.position.maxScrollExtent, greaterThan(250));
          expect(controller.position.extentAfter, lessThan(2));
          await tester.drag(panel, const Offset(0, 220));
          await tester.pumpAndSettle();
          final paused = controller.offset;
          expect(controller.position.extentAfter, greaterThan(100));
          request.events.add(const ChatEvent(text: '\n\n继续输出：旅人仍未开口。'));
          await settleDatabase(tester);
          expect(controller.offset, closeTo(paused, 1));
          final latest = find.byKey(const ValueKey('follow-companion-output'));
          expect(latest, findsOneWidget, reason: 'User scroll must pause the actual outer companion viewport');
          expect(
            latest.hitTestable(),
            findsOneWidget,
            reason: 'Return to latest must be reachable while reading earlier output',
          );
          request.events.add(const ChatEvent(finish: 'stop'));
          await request.events.close();
          await settleDatabase(tester);
          expect(
            latest.hitTestable(),
            findsOneWidget,
            reason: 'Finishing a stream must retain return to latest',
          );
          await tester.tap(latest);
          await settleDatabase(tester);
          expect(controller.position.extentAfter, lessThan(2));
          expect(
            tester.state(find.byType(ContinuousReader)),
            same(readerState),
          );
          expect(
            (await tester.runAsync(() => store.readingState(book)))!.offset,
            position,
          );
          expect((await ai.history(book)).single.status, 'complete');
          expect(tester.takeException(), isNull);
        } finally {
          if (!request.events.isClosed) await request.events.close();
          await tester.pumpWidget(const SizedBox.shrink());
          await closeTestStore(tester, store);
        }
      },
    );
  }
}
