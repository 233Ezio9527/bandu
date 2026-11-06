import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:bandu_reader/ai/chat_client.dart';
import 'package:bandu_reader/ai/key_vault.dart';
import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/ai/task_routes.dart';
import 'package:bandu_reader/core/epub_source.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/library_backup.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/main.dart';
import 'package:bandu_reader/ui/analysis_page.dart';
import 'package:bandu_reader/ui/analysis_results_page.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

class _Vault implements KeyVault {
  @override
  Future<String?> read(String id) async => 'native-offline-only';
  @override
  Future<void> write(String id, String value) async {}
  @override
  Future<void> delete(String id) async {}
}

class _Response extends ChatRequest {
  _Response(this.calls);
  final List<Map<String, Object?>> calls;
  @override
  Stream<ChatEvent> stream(
    ApiProfile profile,
    String key,
    List<Map<String, String>> messages, {
    Uri? testEndpoint,
  }) async* {
    expect(key, 'native-offline-only');
    final source =
        jsonDecode(messages.last['content']!) as Map<String, dynamic>;
    calls.add({
      'model': profile.model,
      'packet': source['packet'],
      'input': source['原文'],
    });
    final text = source['原文'] as String;
    final result = jsonEncode({
      'summary': text.contains('终幕秘密') ? '未读终幕的秘密总结' : '银狐仍在河边。',
      'facts': [],
    });
    yield ChatEvent(text: result.substring(0, result.length ~/ 2));
    await Future<void>.delayed(const Duration(milliseconds: 100));
    yield ChatEvent(
      text: result.substring(result.length ~/ 2),
      usage: 27,
      finish: 'stop',
    );
  }
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  WidgetController.hitTestWarningShouldBeFatal = true;
  testWidgets(
    'native full analysis estimate, run cap, hidden unread outputs and portable backup',
    (tester) async {
      const output = String.fromEnvironment('BANDU_TEST_OUTPUT');
      final root = await Directory(output).createTemp('analysis-v025-'),
          capture = GlobalKey();
      final original = File('${root.path}/originals/book.txt');
      await original.parent.create(recursive: true);
      final first = '第一章 河边\n\n${'银狐在桥边等候。\n\n' * 25}',
          text = '$first第二章 远方\n\n${'这是远处未读的正文。\n\n' * 420}终幕秘密';
      await original.writeAsString(text);
      final sourceHash = (await sha256.bind(original.openRead()).first)
          .toString();
      final store = ReaderStore(File('${root.path}/reader.sqlite')),
          calls = <Map<String, Object?>>[];
      tester.testTextInput.register();
      try {
        final book = await store.addBook('小说解析原生样本', original.path);
        final assembler = BlockAssembler();
        await store.addBlocks(book, [
          ...assembler.add(text),
          ...assembler.finish(),
        ]);
        await store.addChapters(book, [
          ChapterEntry('第一章', '', 0, first.length),
          ChapterEntry('第二章', '', first.length, text.length),
        ]);
        await store.setState(book, 'ready');
        final ai = AiRepository(store);
        await ai.saveProfile(
          const ApiProfile(
            id: 'native',
            name: '原生离线接口',
            baseUrl: 'https://example.invalid',
            model: 'native-base',
            isDefault: true,
            maxTokens: 256,
            retries: 0,
          ),
        );
        await ai.saveSettings(
          book,
          const CompanionSettings(
            profileId: 'native',
            taskRoutes: {
              AiTask.analysis: AiTaskRoute(model: 'native-analysis'),
            },
          ),
        );
        await tester.pumpWidget(
          RepaintBoundary(
            key: capture,
            child: BanduApp(
              store: store,
              library: root,
              vault: _Vault(),
              requestFactory: () => _Response(calls),
            ),
          ),
        );
        await until(
          tester,
          () async => find.text('小说解析原生样本').evaluate().isNotEmpty,
        );
        await tester.tap(find.text('小说解析原生样本'));
        await tester.pumpAndSettle();
        for (var i = 0; i < 25; i++) {
          await tester.pump(const Duration(milliseconds: 100));
        }
        await tester.tap(find.byTooltip('更多'));
        await tester.pumpAndSettle();
        await tester.ensureVisible(find.text('本书小说解析'));
        await tester.tap(find.text('本书小说解析'));
        await until(
          tester,
          () async =>
              find.byType(AnalysisPage).evaluate().isNotEmpty &&
              find.text('本地统计与用量估算').evaluate().isNotEmpty,
        );
        final mode = find.byType(DropdownButtonFormField<String>).first;
        await tester.ensureVisible(mode);
        await tester.tap(mode);
        await tester.pumpAndSettle();
        await tester.tap(find.text('全文预解析').last);
        await tester.pumpAndSettle();
        await tester.enterText(find.byType(TextField).last, '1');
        final estimate = find.widgetWithText(FilledButton, '本地统计与用量估算');
        await reveal(tester, estimate);
        await tester.tap(estimate);
        await until(
          tester,
          () async => find.textContaining('合计约').evaluate().isNotEmpty,
        );
        expect(calls, isEmpty);
        expect((await store.usageTotals()).attempts, 0);
        await tester.pumpAndSettle();
        await screenshot(capture, '${root.path}/estimate.png');
        final prepare = find.widgetWithText(FilledButton, '创建解析任务（暂不请求 AI）');
        await reveal(tester, prepare);
        await tester.tap(prepare);
        await until(
          tester,
          () async => (await store.analysisJobs(book)).isNotEmpty,
        );
        final job = (await store.analysisJobs(book)).single;
        await until(
          tester,
          () async => find.text('开始 / 继续').evaluate().isNotEmpty,
        );
        await reveal(tester, find.text('开始 / 继续'));
        await tester.tap(find.text('开始 / 继续'));
        await until(
          tester,
          () async =>
              (await store.analysisJob(job.id))!.status == 'paused' &&
              (await store.usageTotals()).attempts == 1,
        );
        expect(calls.length, 1);
        expect((await store.usageTotals()).reportedTokens, 27);
        await tester.pumpAndSettle();
        await screenshot(capture, '${root.path}/run-cap.png');
        // The public limit editor is exercised after reaching the soft cap.
        await reveal(tester, find.text('调整本次上限'));
        await tester.tap(find.text('调整本次上限'));
        await tester.pumpAndSettle();
        await tester.enterText(
          find.byKey(const ValueKey('analysis-job-limit')),
          '',
        );
        await tester.tap(find.text('保存本次上限'));
        await tester.pumpAndSettle();
        await reveal(tester, find.text('重试失败分段'));
        await tester.tap(find.text('重试失败分段'));
        await until(
          tester,
          () async => (await store.analysisJob(job.id))!.status == 'complete',
        );
        final progress = await store.analysisProgress(job.id);
        expect(progress.complete, progress.total);
        expect(calls.length, progress.total);
        expect(calls.every((c) => c['model'] == 'native-analysis'), true);
        final read = await store.readRanges(book, text.length - 4, text.length);
        expect(read, isEmpty);
        expect(
          (await store.usageTotals(
            filter: AiUsageFilter(analysisJobId: job.id),
          )).reportedTokens,
          calls.length * 27,
        );
        await reveal(tester, find.text('查看资料与旧版本'));
        await tester.tap(find.text('查看资料与旧版本'));
        await until(
          tester,
          () async =>
              find.byType(AnalysisResultsPage).evaluate().isNotEmpty &&
              find.textContaining('内容已隐藏').evaluate().isNotEmpty,
        );
        expect(find.text('未读终幕的秘密总结'), findsNothing);
        await tester.pumpAndSettle();
        await screenshot(capture, '${root.path}/strict-results.png');
        final backup = LibraryBackup(store, root, root),
            archive = await backup.create(
              Directory('${root.path}/backup-work'),
            );
        final preview = await backup.inspect(archive);
        expect(preview.metadata['schema'], 17);
        final restored = ReaderStore(
          File('${preview.directory}/reader.sqlite'),
        );
        try {
          expect(
            (await restored.analysisProgress(job.id)).complete,
            progress.total,
          );
          expect(
            (await restored.usageTotals(
              filter: AiUsageFilter(analysisJobId: job.id),
            )).reportedTokens,
            calls.length * 27,
          );
          expect(
            (await restored.analysisJob(job.id))!.source,
            (await store.analysisJob(job.id))!.source,
          );
          expect(
            await restored.readRanges(book, text.length - 4, text.length),
            isEmpty,
          );
          expect(
            await restored.customSelect('PRAGMA foreign_key_check').get(),
            isEmpty,
          );
        } finally {
          await restored.close();
        }
        expect(
          (await sha256.bind(original.openRead()).first).toString(),
          sourceHash,
        );
        await File('${root.path}/evidence.json').writeAsString(
          jsonEncode({
            'schema': 17,
            'realApiCalls': 0,
            'mockCalls': calls,
            'progress': {
              'total': progress.total,
              'complete': progress.complete,
            },
            'tokens': calls.length * 27,
            'sourceHash': sourceHash,
            'unreadTailPreserved': true,
            'backupPreservesAnalysis': true,
            'mode': 'Windows Profile software rendering',
          }),
        );
      } catch (error) {
        await File('${root.path}/error.txt').writeAsString('$error');
        try {
          await screenshot(capture, '${root.path}/error.png');
        } catch (_) {}
        rethrow;
      } finally {
        tester.testTextInput.unregister();
        await tester.pumpWidget(const SizedBox.shrink());
        for (var i = 0; i < 5; i++) {
          await tester.pump(const Duration(milliseconds: 100));
        }
        await store.close();
      }
    },
  );
}

Future<void> until(WidgetTester tester, Future<bool> Function() ready) async {
  final clock = Stopwatch()..start();
  while (clock.elapsed < const Duration(seconds: 45)) {
    await tester.pump(const Duration(milliseconds: 100));
    if (await ready()) return;
  }
  throw StateError('Native analysis condition timed out');
}

Future<void> reveal(WidgetTester tester, Finder target) async {
  await tester.scrollUntilVisible(
    target,
    200,
    scrollable: find
        .descendant(
          of: find.byType(ListView).first,
          matching: find.byType(Scrollable),
        )
        .first,
    maxScrolls: 40,
  );
  await tester.pumpAndSettle();
  await tester.ensureVisible(target);
  await tester.pumpAndSettle();
  expect(target.hitTestable(), findsOneWidget);
}

Future<void> screenshot(GlobalKey key, String path) async {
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
