import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/quota_policy.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/ai/task_routes.dart';
import 'package:bandu_reader/ai/usage_quota.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/core/source_fingerprint.dart';
import 'package:bandu_reader/ui/ai_quota_page.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'helpers/real_ui_wait.dart';

Future<void> reveal(WidgetTester tester, Finder target) async {
  final scroll = find
      .descendant(
        of: find.byType(ListView).first,
        matching: find.byType(Scrollable),
      )
      .first;
  await tester.scrollUntilVisible(
    target,
    150,
    scrollable: scroll,
    maxScrolls: 40,
  );
  await tester.pumpAndSettle();
  await tester.ensureVisible(target);
  await tester.pumpAndSettle();
  expect(target.hitTestable(), findsOneWidget);
}

void main() {
  testWidgets(
    'old-version quota page edits the current family policy and checks pending older-source attempts',
    (tester) async {
      final store = ReaderStore.forTest(NativeDatabase.memory());
      final ai = AiRepository(store);
      final data = (await tester.runAsync(() async {
        final old = await store.addBook('旧原文', '/old.txt'),
            next = await store.addBook('新版', '/new.txt');
        await store.setState(old, 'ready');
        await store.setState(next, 'ready');
        await store.saveOriginalFingerprint(
          old,
          '书.txt',
          'txt',
          SourceFingerprint('a' * 64, 1),
        );
        await store.saveOriginalFingerprint(
          next,
          '书.txt',
          'txt',
          SourceFingerprint('b' * 64, 2),
        );
        await ai.saveSettings(
          old,
          const CompanionSettings(
            quota: AiQuotaPolicy(mode: AiQuotaMode.pause, limit: 1000),
          ),
        );
        await store.publishSourceVersion(
          await store.sourceUpdateTarget(old),
          next,
        );
        await ai.saveSettings(
          next,
          const CompanionSettings(
            quota: AiQuotaPolicy(mode: AiQuotaMode.pause, limit: 10),
          ),
        );
        Future<int> attempt(String call) => store.beginUsageAttempt(
          bookId: old,
          callId: call,
          attempt: 1,
          task: 'explanation',
          profileId: 'synthetic',
          profileName: '离线',
          model: 'offline',
          inputBytes: 1,
          messageCount: 1,
          outputLimit: 64,
        );
        final used = await attempt('family-used');
        await store.updateUsageAttempt(
          used,
          outputBytes: 0,
          reportedTotal: 10,
          state: 'complete',
        );
        return (old, next, await attempt('family-pending'));
      }))!;
      try {
        await tester.pumpWidget(
          MaterialApp(
            home: AiQuotaPage(repository: ai, bookId: data.$1),
          ),
        );
        await waitForRealUi(
          tester,
          () => find.text('本轮接口报告 10 token').evaluate().isNotEmpty,
        );
        expect(
          tester
              .widget<TextField>(find.byKey(const ValueKey('quota-limit')))
              .controller!
              .text,
          '10',
        );
        Future<void> reset() async {
          await reveal(tester, find.byKey(const ValueKey('quota-reset')));
          await tester.tap(find.byKey(const ValueKey('quota-reset')));
          await tester.pumpAndSettle();
          await tester.tap(find.text('开始新一轮'));
        }

        await reset();
        await waitForRealUi(
          tester,
          () => find.text('本书仍有 AI 请求进行中，请结束后再开始新一轮').evaluate().isNotEmpty,
        );
        expect(
          (await tester.runAsync(() => ai.settings(data.$2)))!
              .quota
              .afterAttemptId,
          0,
        );
        await tester.runAsync(
          () => store.updateUsageAttempt(
            data.$3,
            outputBytes: 0,
            reportedTotal: 0,
            state: 'complete',
          ),
        );
        await reset();
        await waitForRealUi(
          tester,
          () => find.text('新一轮额度已开始，历史保留').evaluate().isNotEmpty,
        );
        expect(
          (await tester.runAsync(() => ai.settings(data.$2)))!
              .quota
              .afterAttemptId,
          data.$3,
        );
        expect(
          (await tester.runAsync(() => ai.settings(data.$1)))!.quota.limit,
          1000,
        );
        expect(
          (await tester.runAsync(() => checkBookQuota(store, data.$1)))!
              .countedTokens,
          0,
        );
        expect(
          (await tester.runAsync(() => store.usageTotals(bookId: data.$1)))!
              .attempts,
          2,
        );
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.runAsync(store.close);
      }
    },
  );
  for (final size in [
    const Size(393, 852),
    const Size(852, 393),
    const Size(800, 1280),
    const Size(1280, 800),
  ]) {
    testWidgets(
      'quota saves with keyboard, pending reset refuses, next round retains history at $size',
      (tester) async {
        await tester.binding.setSurfaceSize(size);
        addTearDown(() {
          tester.view.resetViewInsets();
          tester.view.resetDevicePixelRatio();
          return tester.binding.setSurfaceSize(null);
        });
        tester.view.devicePixelRatio = 1;
        final store = ReaderStore.forTest(NativeDatabase.memory());
        addTearDown(store.close);
        final ai = AiRepository(store);
        final book = (await tester.runAsync(() async {
          final book = await store.addBook('额度布局', '/synthetic.txt');
          await ai.saveSettings(
            book,
            const CompanionSettings(
              profileId: 'kept-api',
              prompt: '保留偏好',
              taskRoutes: {AiTask.followUp: AiTaskRoute(model: 'kept-model')},
            ),
          );
          final id = await store.beginUsageAttempt(
            bookId: book,
            callId: 'seed',
            attempt: 1,
            task: 'explanation',
            profileId: 'kept-api',
            profileName: '接口',
            model: '模型',
            inputBytes: 1,
            messageCount: 1,
            outputLimit: 64,
          );
          await store.updateUsageAttempt(
            id,
            outputBytes: 10,
            reportedTotal: 10,
            state: 'complete',
          );
          return book;
        }))!;
        await tester.pumpWidget(
          MaterialApp(
            home: AiQuotaPage(repository: ai, bookId: book),
          ),
        );
        await waitForRealUi(
          tester,
          () => find.text('本轮接口报告 10 token').evaluate().isNotEmpty,
        );
        final mode = find.byKey(const ValueKey('quota-mode-unlimited'));
        await reveal(tester, mode);
        await tester.tap(mode);
        await tester.pumpAndSettle();
        await tester.tap(find.text('暂停后续请求').last);
        await tester.pumpAndSettle();
        final input = find.byKey(const ValueKey('quota-limit'));
        await reveal(tester, input);
        await tester.enterText(input, '5');
        tester.view.viewInsets = const FakeViewPadding(bottom: 240);
        await tester.pump();
        final save = find.byKey(const ValueKey('quota-save'));
        await reveal(tester, save);
        await tester.tap(save);
        await waitForRealUi(
          tester,
          () => find.text('本书额度已保存').evaluate().isNotEmpty,
        );
        await tester.runAsync(() async {
          final settings = await ai.settings(book);
          expect(settings.quota.mode, AiQuotaMode.pause);
          expect(settings.quota.limit, 5);
          expect(settings.prompt, '保留偏好');
          expect(settings.taskRoutes[AiTask.followUp]!.model, 'kept-model');
        });
        tester.view.viewInsets = const FakeViewPadding();
        tester.testTextInput.hide();
        await tester.pumpAndSettle();
        final pending = (await tester.runAsync(
          () => store.beginUsageAttempt(
            bookId: book,
            callId: 'pending',
            attempt: 1,
            task: 'ideaDiscussion',
            profileId: 'kept-api',
            profileName: '接口',
            model: '模型',
            inputBytes: 1,
            messageCount: 1,
            outputLimit: 64,
          ),
        ))!;
        final reset = find.byKey(const ValueKey('quota-reset'));
        await reveal(tester, reset);
        await tester.tap(reset);
        await tester.pumpAndSettle();
        await tester.tap(find.widgetWithText(FilledButton, '开始新一轮'));
        await tester.pumpAndSettle();
        await waitForRealUi(
          tester,
          () => find.text('本书仍有 AI 请求进行中，请结束后再开始新一轮').evaluate().isNotEmpty,
        );
        await tester.runAsync(() async {
          expect((await ai.settings(book)).quota.afterAttemptId, 0);
          await store.updateUsageAttempt(
            pending,
            outputBytes: 2,
            reportedTotal: 3,
            state: 'complete',
          );
        });
        await reveal(tester, reset);
        await tester.tap(reset);
        await tester.pumpAndSettle();
        await tester.tap(find.widgetWithText(FilledButton, '开始新一轮'));
        await tester.pumpAndSettle();
        await waitForRealUi(
          tester,
          () => find.text('新一轮额度已开始，历史保留').evaluate().isNotEmpty,
        );
        await tester.scrollUntilVisible(
          find.text('本轮接口报告 0 token'),
          -150,
          scrollable: find
              .descendant(
                of: find.byType(ListView).first,
                matching: find.byType(Scrollable),
              )
              .first,
        );
        await tester.pumpAndSettle();
        expect(find.text('本轮接口报告 0 token'), findsOneWidget);
        await tester.runAsync(() async {
          final settings = await ai.settings(book);
          expect(settings.quota.afterAttemptId, pending);
          expect((await store.usageTotals(bookId: book)).reportedTokens, 13);
          expect((await checkBookQuota(store, book)).countedTokens, 0);
        });
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox());
      },
    );
  }
}
