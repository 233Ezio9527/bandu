import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:bandu_reader/ai/chat_client.dart';
import 'package:bandu_reader/ai/key_vault.dart';
import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/quota_policy.dart';
import 'package:bandu_reader/ai/usage_quota.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/ai/task_routes.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/library_backup.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/main.dart';
import 'package:bandu_reader/ui/epub_surface.dart';
import 'package:bandu_reader/ui/companion_topic.dart';
import 'package:bandu_reader/ui/ai_quota_page.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

class _Vault implements KeyVault {
  @override
  Future<String?> read(String id) async => 'native-test-only';
  @override
  Future<void> write(String id, String value) async {}
  @override
  Future<void> delete(String id) async {}
}

class _Response extends ChatRequest {
  _Response(this.models);
  final List<String> models;
  @override
  Stream<ChatEvent> stream(
    ApiProfile profile,
    String key,
    List<Map<String, String>> messages, {
    Uri? testEndpoint,
  }) async* {
    expect(key, 'native-test-only');
    models.add(profile.model);
    yield const ChatEvent(text: '## 原生离线测试\n\n');
    await Future<void>.delayed(const Duration(milliseconds: 80));
    yield ChatEvent(
      text: '${profile.model}：银狐走过石桥。',
      usage: 13,
      finish: 'stop',
    );
  }
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  WidgetController.hitTestWarningShouldBeFatal = true;
  testWidgets(
    'quota pause prevents dispatch, new round and manual regeneration retain versions, filters and schema16 backup',
    (tester) async {
      const output = String.fromEnvironment('BANDU_TEST_OUTPUT');
      final root = await Directory(output).createTemp('ai-quota-v024-');
      final original = File('${root.path}/originals/scene.txt');
      await original.parent.create(recursive: true);
      const text =
          '第一章 石桥\n\n银狐走过石桥，林舟在桥边等候。\n\n林舟展开旧地图，银狐看向河岸。\n\n第二章 远方\n\n这里仍是未读内容。';
      await original.writeAsString(text);
      final sourceHash = (await sha256.bind(original.openRead()).first)
          .toString();
      final store = ReaderStore(File('${root.path}/reader.sqlite')),
          capture = GlobalKey();
      final ai = AiRepository(store), models = <String>[];
      tester.testTextInput.register();
      Future<void> menu(String label) async {
        await tester.tap(find.byTooltip('更多'));
        await tester.pumpAndSettle();
        await tester.ensureVisible(find.text(label));
        await tester.pumpAndSettle();
        await tester.tap(find.text(label));
      }

      Future<void> stage(String name) =>
          File('${root.path}/stage.txt').writeAsString(name, flush: true);
      try {
        final id = await store.addBook('任务与用量 · 原生测试', original.path);
        await store.addBlocks(id, [const TextBlock(0, 0, text)]);
        await store.setState(id, 'ready');
        await ai.saveProfile(
          const ApiProfile(
            id: 'native',
            name: '原生接口',
            baseUrl: 'https://example.invalid/v1',
            model: 'native-base',
            isDefault: true,
            requestUsage: true,
          ),
        );
        await ai.saveSettings(
          id,
          const CompanionSettings(
            profileId: 'native',
            recall: false,
            taskRoutes: {AiTask.followUp: AiTaskRoute(model: 'ui-follow')},
          ),
        );
        await tester.pumpWidget(
          RepaintBoundary(
            key: capture,
            child: BanduApp(
              store: store,
              library: root,
              vault: _Vault(),
              requestFactory: () => _Response(models),
            ),
          ),
        );
        await _until(
          tester,
          () async => find.text('任务与用量 · 原生测试').evaluate().isNotEmpty,
        );
        await tester.tap(find.text('任务与用量 · 原生测试'));
        await _until(
          tester,
          () async => find.byType(EpubSurface).evaluate().isNotEmpty,
        );
        await stage('editing task model through settings');
        await tester.tap(find.byTooltip('本书伴读设置'));
        await _until(
          tester,
          () async =>
              find.byKey(const ValueKey('task-routes')).evaluate().isNotEmpty,
        );
        await tester.tap(find.byKey(const ValueKey('task-routes')));
        await tester.pumpAndSettle();
        final model = find.byKey(const ValueKey('task-model-explanation'));
        await tester.ensureVisible(model);
        await tester.enterText(model, 'ui-explain');
        await tester.tap(find.text('保存'));
        await tester.pumpAndSettle();
        await _revealList(tester, find.text('保存本书设置'));
        await tester.tap(find.text('保存本书设置'));
        await _until(
          tester,
          () async => find.byType(EpubSurface).evaluate().isNotEmpty,
        );
        expect(
          (await ai.settings(id)).taskRoutes[AiTask.explanation],
          const AiTaskRoute(model: 'ui-explain'),
        );
        await stage('real mouse selected explanation');
        for (var i = 0; i < 24; i++) {
          await tester.pump(const Duration(milliseconds: 100));
        }
        final from = text.indexOf('银狐'), to = text.indexOf('等候') + 2;
        final body = tester.state<EpubSurfaceState>(
          find.byType(EpubSurface).first,
        );
        final gesture = await tester.startGesture(
          body.pointForSource(from)! + const Offset(0, 10),
          kind: ui.PointerDeviceKind.mouse,
        );
        await tester.pump(const Duration(milliseconds: 50));
        await gesture.moveTo(body.pointForSource(to)! + const Offset(0, 10));
        await tester.pump();
        await gesture.up();
        await _until(
          tester,
          () async => find.text('原文 [$from, $to)').evaluate().isNotEmpty,
        );
        await tester.tap(find.text('解释选文'));
        await _until(tester, () async {
          final rows = await ai.history(id);
          return rows.length == 1 && rows.single.status == 'complete';
        });
        await tester.pumpAndSettle();
        final first = (await ai.history(id)).single;
        expect(first.profile.model, 'ui-explain');
        expect(first.settings.strict, true);
        expect(first.source.text, text.substring(from, to));
        await _capture(capture, '${root.path}/explanation.png');
        final discuss = find.text('追问 / 继续讨论');
        await tester.ensureVisible(discuss);
        await tester.pumpAndSettle();
        await tester.tap(discuss);
        await tester.pumpAndSettle();
        await tester.enterText(
          find.byKey(const ValueKey('follow-up-input')),
          '他为什么在桥边等候？',
        );
        await tester.tap(find.text('发送追问'));
        await _until(tester, () async {
          final rows = await ai.history(id);
          return rows.length == 2 && rows.first.status == 'complete';
        });
        expect((await ai.history(id)).first.profile.model, 'ui-follow');
        expect(find.byType(CompanionTopicPage), findsOneWidget);
        await tester.pageBack();
        await tester.pumpAndSettle();
        await stage('API connection probe recorded globally');
        await menu('API 池');
        await _until(
          tester,
          () async => find.text('原生接口 · 默认').evaluate().isNotEmpty,
        );
        await tester.tap(find.text('原生接口 · 默认'));
        await tester.pumpAndSettle();
        final probe = find.text('测试流式连接 · 少量 token');
        await _revealList(tester, probe);
        await tester.tap(probe);
        await _until(
          tester,
          () async => (await store.usageTotals()).reportedTokens == 39,
        );
        await tester.pageBack();
        await tester.pumpAndSettle();
        await tester.pageBack();
        await tester.pumpAndSettle();
        await menu('AI 用量');
        await _until(
          tester,
          () async => find.text('接口报告 26 token').evaluate().isNotEmpty,
        );
        await tester.tap(find.text('全书库'));
        await _until(
          tester,
          () async => find.text('接口报告 39 token').evaluate().isNotEmpty,
        );
        await tester.pumpAndSettle();
        await _capture(capture, '${root.path}/usage-all.png');
        await stage('native API task and date filters');
        await tester.tap(find.byKey(const ValueKey('usage-filters')));
        await _until(
          tester,
          () async => find.text('筛选 AI 用量').evaluate().isNotEmpty,
        );
        await _choose(
          tester,
          find.byKey(const ValueKey('usage-profile-filter')),
          '原生接口 · native',
        );
        await _choose(
          tester,
          find.byKey(const ValueKey('usage-task-filter')),
          '伴读追问',
        );
        await _choose(
          tester,
          find.byKey(const ValueKey('usage-date-filter-0')),
          '今天',
        );
        await tester.tap(find.byKey(const ValueKey('usage-filter-apply')));
        await _until(
          tester,
          () async => find.text('接口报告 13 token').evaluate().isNotEmpty,
        );
        await tester.pumpAndSettle();
        await _capture(capture, '${root.path}/usage-filtered.png');
        await stage('per-book quota through real settings page');
        await tester.tap(find.byKey(const ValueKey('usage-quota')));
        await _until(
          tester,
          () async =>
              find.byType(AiQuotaPage).evaluate().isNotEmpty &&
              find.text('本轮接口报告 26 token').evaluate().isNotEmpty,
        );
        await _revealList(
          tester,
          find.byKey(const ValueKey('quota-mode-unlimited')),
        );
        await tester.tap(find.byKey(const ValueKey('quota-mode-unlimited')));
        await tester.pumpAndSettle();
        await tester.tap(find.text('暂停后续请求').last);
        await tester.pumpAndSettle();
        await _revealList(tester, find.byKey(const ValueKey('quota-limit')));
        await tester.enterText(find.byKey(const ValueKey('quota-limit')), '20');
        await _revealList(tester, find.byKey(const ValueKey('quota-save')));
        await tester.tap(find.byKey(const ValueKey('quota-save')));
        await _until(
          tester,
          () async => find.text('本书额度已保存').evaluate().isNotEmpty,
        );
        expect((await ai.settings(id)).quota.mode, AiQuotaMode.pause);
        await tester.pumpAndSettle();
        await _capture(capture, '${root.path}/quota-saved.png');
        await tester.pageBack();
        await tester.pumpAndSettle();
        await tester.pageBack();
        await tester.pumpAndSettle();
        await stage('quota blocks follow-up before transport');
        final follow = find.text('追问 / 继续讨论');
        await tester.ensureVisible(follow);
        await tester.pumpAndSettle();
        await tester.tap(follow);
        await tester.pumpAndSettle();
        await tester.enterText(
          find.byKey(const ValueKey('follow-up-input')),
          '这一问应当被额度暂停',
        );
        await tester.tap(find.text('发送追问'));
        await _until(tester, () async {
          final history = await ai.history(id);
          return history.length == 3 && history.first.status == 'failed';
        });
        expect((await ai.history(id)).first.error, contains('额度'));
        expect(models.length, 3);
        expect((await store.usageTotals()).attempts, 3);
        await tester.pumpAndSettle();
        await _capture(capture, '${root.path}/quota-blocked.png');
        await tester.pageBack();
        await tester.pumpAndSettle();
        await menu('AI 用量');
        await _until(
          tester,
          () async =>
              find.byKey(const ValueKey('usage-quota')).evaluate().isNotEmpty,
        );
        await tester.tap(find.byKey(const ValueKey('usage-quota')));
        await _until(
          tester,
          () async => find.text('本轮接口报告 26 token').evaluate().isNotEmpty,
        );
        await _revealList(tester, find.byKey(const ValueKey('quota-reset')));
        await tester.tap(find.byKey(const ValueKey('quota-reset')));
        await tester.pumpAndSettle();
        await tester.tap(find.widgetWithText(FilledButton, '开始新一轮'));
        await _until(
          tester,
          () async => find.text('新一轮额度已开始，历史保留').evaluate().isNotEmpty,
        );
        expect((await ai.settings(id)).quota.afterAttemptId, 2);
        expect((await checkBookQuota(store, id)).countedTokens, 0);
        await tester.pageBack();
        await tester.pumpAndSettle();
        await tester.pageBack();
        await tester.pumpAndSettle();
        await stage('manual regeneration after new round');
        final regenerate = find.text('重新生成 · 保留此版本');
        await tester.ensureVisible(regenerate);
        await tester.pumpAndSettle();
        await tester.tap(regenerate);
        await _until(tester, () async {
          final history = await ai.history(id);
          return history.length == 4 && history.first.status == 'complete';
        });
        expect(
          (await ai.history(id)).where((r) => r.status == 'failed').length,
          1,
        );
        expect((await checkBookQuota(store, id)).countedTokens, 13);
        expect((await store.usageTotals()).reportedTokens, 52);
        await tester.pumpAndSettle();
        await _capture(capture, '${root.path}/quota-regenerated.png');
        expect(models, ['ui-explain', 'ui-follow', 'native-base', 'ui-follow']);
        final rows = await store.usageAttempts();
        expect(rows.length, 4);
        expect(
          rows.every((r) => r.state == 'complete' && r.reportedTotal == 13),
          true,
        );
        expect(rows.singleWhere((r) => r.task == 'apiProbe').bookId, isNull);
        expect(rows.singleWhere((r) => r.task == 'apiProbe').outputLimit, 64);
        expect((await store.usageTotals(bookId: id)).calls, 3);
        await stage('schema16 full backup');
        final backup = LibraryBackup(store, root, root);
        final archive = await backup.create(
          Directory('${root.path}/backup-work'),
        );
        final preview = await backup.inspect(archive);
        expect(preview.metadata['schema'], 16);
        final restored = ReaderStore(
          File('${preview.directory}/reader.sqlite'),
        );
        try {
          expect((await restored.usageTotals()).reportedTokens, 52);
          expect((await restored.usageAttempts()).length, 4);
          expect(
            (await AiRepository(restored).settings(id)).quota.afterAttemptId,
            2,
          );
          expect(
            (await AiRepository(restored).settings(id)).taskRoutes,
            (await ai.settings(id)).taskRoutes,
          );
        } finally {
          await restored.close();
        }
        expect(
          (await sha256.bind(original.openRead()).first).toString(),
          sourceHash,
        );
        expect(
          await store.readRanges(id, text.indexOf('这里仍是'), text.length),
          isEmpty,
        );
        expect(tester.takeException(), isNull);
        await File('${root.path}/report.json').writeAsString(
          jsonEncode({
            'verified': true,
            'schema': 16,
            'sourceSha256': sourceHash,
            'models': models,
            'selected': [from, to],
            'knownTokens': 52,
            'bookTokens': 39,
            'attempts': 4,
            'realRequests': 0,
            'mockRequests': 4,
            'blockedRequests': 1,
            'quotaAfterAttemptId': 2,
            'roundTokens': 13,
            'filteredTokensBeforeQuota': 13,
            'unknownAttempts': 0,
            'backupBytes': await archive.length(),
            'sourceUnchanged': true,
            'unreadGapPreserved': true,
            'mode': 'Windows Profile software rendering',
          }),
        );
      } catch (error) {
        await File('${root.path}/error.txt').writeAsString('$error');
        try {
          await _capture(capture, '${root.path}/error.png');
        } catch (_) {}
        rethrow;
      } finally {
        tester.testTextInput.unregister();
        await tester.pumpWidget(const SizedBox());
        for (var i = 0; i < 5; i++) {
          await tester.pump(const Duration(milliseconds: 100));
        }
        await store.close();
      }
    },
  );
}

Future<void> _until(WidgetTester tester, Future<bool> Function() ready) async {
  final watch = Stopwatch()..start();
  while (watch.elapsed < const Duration(seconds: 45)) {
    await tester.pump(const Duration(milliseconds: 100));
    if (await ready()) {
      return;
    }
  }
  throw StateError('Native task/usage condition timed out');
}

Future<void> _revealList(WidgetTester tester, Finder target) async {
  final scroll = find
      .descendant(
        of: find.byType(ListView).first,
        matching: find.byType(Scrollable),
      )
      .first;
  await tester.scrollUntilVisible(
    target,
    250,
    scrollable: scroll,
    maxScrolls: 40,
  );
  await tester.pumpAndSettle();
  await tester.ensureVisible(target);
  await tester.pumpAndSettle();
  expect(target.hitTestable(), findsOneWidget);
}

Future<void> _capture(GlobalKey key, String path) async {
  final image =
      await (key.currentContext!.findRenderObject() as RenderRepaintBoundary)
          .toImage();
  try {
    final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
    await File(path).writeAsBytes(bytes!.buffer.asUint8List());
  } finally {
    image.dispose();
  }
}

Future<void> _choose(WidgetTester tester, Finder dropdown, String label) async {
  await tester.ensureVisible(dropdown);
  await tester.pumpAndSettle();
  await tester.tap(dropdown);
  await tester.pumpAndSettle();
  if (find.text(label).evaluate().isEmpty) {
    await tester.scrollUntilVisible(
      find.text(label),
      label.startsWith('全部') ? -100 : 100,
      scrollable: find.byType(Scrollable).last,
      maxScrolls: 20,
    );
    await tester.pumpAndSettle();
  }
  final option = find.text(label).last;
  await tester.ensureVisible(option);
  await tester.pumpAndSettle();
  expect(option.hitTestable(), findsOneWidget);
  await tester.tap(option);
  await tester.pumpAndSettle();
}
