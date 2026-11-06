import 'dart:io';

import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/ai/session.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/ui/companion_topic.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'ai_repository_test.dart' show MemoryVault;
import 'conversation_test.dart' show ImmediateRequest, ControlledRequest;
import 'reading_workflow_test.dart' show closeTestStore;

Future<void> pumpUntil(
  WidgetTester tester,
  bool Function() done, {
  String Function()? state,
}) async {
  for (var i = 0; i < 300 && !done(); i++) {
    await tester.pump(const Duration(milliseconds: 30));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 30)),
    );
  }
  await tester.pump();
  expect(done(), true, reason: state?.call());
}

void main() {
  for (final size in [
    const Size(393, 852),
    const Size(852, 393),
    const Size(800, 1280),
    const Size(1280, 800),
  ]) {
    testWidgets(
      'topic follow-up fits $size with keyboard and keeps editable draft',
      (tester) async {
        await tester.binding.setSurfaceSize(size);
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1;
        tester.view.viewInsets = FakeViewPadding(
          bottom: size.width < 900 ? 200 : 0,
        );
        addTearDown(() async {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
          tester.view.resetViewInsets();
          await tester.binding.setSurfaceSize(null);
        });
        late Directory temp;
        late ReaderStore store;
        late AiRepository repository;
        late AiExplanation root;
        late SourceSelection source;
        final vault = MemoryVault();
        await vault.write('test', 'synthetic-key');
        await tester.runAsync(() async {
          temp = await Directory.systemTemp.createTemp('bandu-topic-ui-');
          store = ReaderStore(File('${temp.path}/reader.sqlite'));
          repository = AiRepository(store);
          final book = await store.addBook('书', 'test.txt');
          await store.addBlocks(book, [const TextBlock(0, 0, '小鹿提醒同伴离开。')]);
          source = await store.selection(book, 0, 9);
          const profile = ApiProfile(
            id: 'test',
            name: '测试',
            baseUrl: 'https://example.com',
            model: 'test',
            isDefault: true,
          );
          await repository.saveProfile(profile);
          await repository.saveSettings(
            book,
            const CompanionSettings(profileId: 'test'),
          );
          root = await repository.create(
            source,
            profile,
            const CompanionSettings(profileId: 'test'),
          );
          root = root.update(status: 'complete', content: '初始解释');
          await repository.save(root);
        });
        final session = CompanionSession(
          repository,
          vault,
          scopeProvider: () => source,
          requestFactory: () => ImmediateRequest((_) {}),
        );
        try {
          await tester.pumpWidget(
            MaterialApp(
              home: CompanionTopicPage(
                repository: repository,
                session: session,
                initial: root,
              ),
            ),
          );
          await pumpUntil(
            tester,
            () => find.text('初始解释').evaluate().isNotEmpty,
          );
          final input = find.byKey(const ValueKey('follow-up-input'));
          await tester.enterText(input, '为什么这么做？');
          await tester.tap(find.text('发送追问'));
          await pumpUntil(
            tester,
            () => session.current?.question == '为什么这么做？' && !session.busy,
          );
          expect(tester.takeException(), isNull);
          expect(session.current!.replyTo, root.id);
          expect(tester.widget<TextField>(input).enabled, isNot(false));
          await tester.enterText(input, '待续的想法');
          await tester.pump(const Duration(milliseconds: 600));
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 100)),
          );
          await tester.pump();
          await tester.runAsync(() async {
            expect(await repository.draft(root.topic), '待续的想法');
          });
          expect(tester.takeException(), isNull);
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          session.dispose();
          await closeTestStore(tester, store);
          await tester.runAsync(() async {
            await temp.delete(recursive: true);
          });
        }
      },
    );
  }
  testWidgets(
    'generation allows typing and queuing a follow-up before stopping',
    (tester) async {
      late Directory temp;
      late ReaderStore store;
      late AiRepository repository;
      late AiExplanation root;
      late SourceSelection source;
      final vault = MemoryVault();
      await vault.write('test', 'fake');
      await tester.runAsync(() async {
        temp = await Directory.systemTemp.createTemp('bandu-topic-queue-ui-');
        store = ReaderStore(File('${temp.path}/reader.sqlite'));
        repository = AiRepository(store);
        final book = await store.addBook('书', 'test.txt');
        await store.addBlocks(book, [const TextBlock(0, 0, '可供解释的文字。')]);
        source = await store.selection(book, 0, 8);
        const profile = ApiProfile(
          id: 'test',
          name: '测试',
          baseUrl: 'https://example.com',
          model: 'test',
          isDefault: true,
        );
        await repository.saveProfile(profile);
        await repository.saveSettings(
          book,
          const CompanionSettings(profileId: 'test'),
        );
        root = await repository.create(
          source,
          profile,
          const CompanionSettings(profileId: 'test'),
        );
        root = root.update(content: '初始解释', status: 'complete');
        await repository.save(root);
      });
      final request = ControlledRequest();
      final session = CompanionSession(
        repository,
        vault,
        scopeProvider: () => source,
        requestFactory: () => request,
      );
      try {
        await tester.pumpWidget(
          MaterialApp(
            home: CompanionTopicPage(
              repository: repository,
              session: session,
              initial: root,
            ),
          ),
        );
        await pumpUntil(tester, () => find.text('初始解释').evaluate().isNotEmpty);
        final input = find.byKey(const ValueKey('follow-up-input'));
        await tester.enterText(input, '第一问');
        await tester.tap(find.text('发送追问'));
        await pumpUntil(tester, () => session.current?.question == '第一问');
        // Current is assigned while dispatch is still asynchronous. Queue only
        // after the first controlled stream actually has an active listener.
        await pumpUntil(tester, () => request.events.hasListener);
        await tester.enterText(input, '紧接着问');
        await tester.tap(find.text('排队追问'));
        await pumpUntil(
          tester,
          () => session.queued.length == 1,
          state: () =>
              'busy=${session.busy}; current=${session.current?.question}/${session.current?.status}; error=${session.current?.error}; listener=${request.events.hasListener}',
        );
        expect(session.queued.single.replyTo, session.current!.id);
        await tester.tap(find.byTooltip('停止并暂停队列'));
        await pumpUntil(tester, () => !session.busy);
        expect(tester.takeException(), isNull);
      } finally {
        await session.stop(paused: true);
        await pumpUntil(tester, () => !session.busy);
        await tester.pumpWidget(const SizedBox.shrink());
        session.dispose();
        await closeTestStore(tester, store);
        await tester.runAsync(() async {
          await temp.delete(recursive: true);
        });
      }
    },
  );
}
