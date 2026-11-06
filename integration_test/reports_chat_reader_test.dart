import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/ai/chat_client.dart';
import 'package:bandu_reader/ai/key_vault.dart';
import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/ai/task_routes.dart';
import 'package:bandu_reader/ai/work_coordinator.dart';
import 'package:bandu_reader/analysis/controller.dart';
import 'package:bandu_reader/core/epub_source.dart';
import 'package:bandu_reader/core/read_scope.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/library_backup.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/main.dart';
import 'package:bandu_reader/reports/export.dart';
import 'package:bandu_reader/ui/book_chat.dart';
import 'package:bandu_reader/ui/companion_topic.dart';
import 'package:bandu_reader/ui/reports_page.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import 'analysis_reader_test.dart' show until, reveal, screenshot;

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
    ApiProfile p,
    String key,
    List<Map<String, String>> messages, {
    Uri? testEndpoint,
  }) async* {
    expect(key, 'native-offline-only');
    final raw = jsonDecode(messages.last['content']!) as Map;
    calls.add({'model': p.model, 'messages': messages});
    final answer = p.model == 'native-analysis'
        ? jsonEncode({
            'summary': (raw['原文'] as String).contains('终幕秘密')
                ? '未读终幕秘密'
                : '银狐在桥边等候旅人，原因仍需验证。',
            'facts': [],
          })
        : p.model == 'native-report'
        ? jsonEncode({
            'brief': '银狐沿河等待旅人，动机仍不确定；本报告仅覆盖所提供材料。',
            'sections': [
              {
                'heading': '情节与人物',
                'body': '银狐持续在桥边等待，提供的原文没有确认他的最终目的。',
                'refs': [1],
                'inferred': false,
              },
              {
                'heading': '动机与伏笔',
                'body': '等待可能与他手中的旧地图有关。这属于推测，需要后续原文验证。',
                'refs': [1],
                'inferred': true,
              },
            ],
          })
        : '## 银狐为何等待\n\n根据所附 R1 原文，银狐仍在桥边等待旅人。\n\n**动机尚不能确认**。AI 整理资料也需要与原文核对。';
    final middle = answer.length ~/ 2;
    yield ChatEvent(text: answer.substring(0, middle));
    await Future<void>.delayed(const Duration(milliseconds: 100));
    yield ChatEvent(text: answer.substring(middle), usage: 31, finish: 'stop');
  }
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  WidgetController.hitTestWarningShouldBeFatal = true;
  testWidgets(
    'native scoped parsed-material chat, hierarchical report, Chinese PDF and complete backup',
    (tester) async {
      const output = String.fromEnvironment('BANDU_TEST_OUTPUT');
      final root = await Directory(output).createTemp('reports-chat-v026-'),
          capture = GlobalKey();
      final original = File('${root.path}/originals/book.txt');
      await original.parent.create(recursive: true);
      final parts = [
        for (var i = 0; i < 5; i++)
          '第${i + 1}章 河边\n\n${'银狐在桥边等候旅人，手中的旧地图还没有展开。\n\n' * 10}',
        '第六章 继续阅读\n\n${'银狐仍在河岸行走。眼前的桥尚未过完。\n\n' * 100}终幕秘密',
      ];
      final text = parts.join(), position = parts.take(5).join().length;
      await original.writeAsString(text);
      final hash = (await sha256.bind(original.openRead()).first).toString();
      final store = ReaderStore(File('${root.path}/reader.sqlite')),
          calls = <Map<String, Object?>>[];
      tester.testTextInput.register();
      try {
        final book = await store.addBook('整书聊天与报告原生样本', original.path),
            assembler = BlockAssembler();
        await store.addBlocks(book, [
          ...assembler.add(text),
          ...assembler.finish(),
        ]);
        var start = 0;
        await store.addChapters(book, [
          for (var i = 0; i < parts.length; i++)
            ChapterEntry('第${i + 1}章', '', start, (start += parts[i].length)),
        ]);
        await store.setState(book, 'ready');
        await store.markRead(book, [SourceRange(0, position)]);
        await store.saveReadingState(
          book,
          ReadingState(offset: position, chapterOrdinal: 5),
        );
        final ai = AiRepository(store);
        await ai.saveProfile(
          const ApiProfile(
            id: 'native',
            name: '原生离线接口',
            baseUrl: 'https://example.invalid',
            model: 'native-base',
            isDefault: true,
            maxTokens: 512,
            retries: 0,
          ),
        );
        await ai.saveSettings(
          book,
          const CompanionSettings(
            profileId: 'native',
            taskRoutes: {
              AiTask.analysis: AiTaskRoute(model: 'native-analysis'),
              AiTask.deepReport: AiTaskRoute(model: 'native-report'),
              AiTask.wholeBookChat: AiTaskRoute(model: 'native-chat'),
            },
          ),
        );
        final analysis = AnalysisController(
          ai,
          _Vault(),
          coordinator: AiWorkCoordinator(),
          requestFactory: () => _Response(calls),
        );
        await analysis.start(
          await analysis.prepare(await analysis.estimate(book), mode: 'full'),
        );
        analysis.dispose();
        final analysisCalls = calls.length;
        await tester.pumpWidget(
          RepaintBoundary(
            key: capture,
            child: BanduApp(
              store: store,
              library: original.parent,
              container: root,
              vault: _Vault(),
              requestFactory: () => _Response(calls),
            ),
          ),
        );
        await until(
          tester,
          () async => find.text('整书聊天与报告原生样本').evaluate().isNotEmpty,
        );
        await tester.tap(find.text('整书聊天与报告原生样本'));
        await tester.pumpAndSettle();
        for (var i = 0; i < 25; i++) {
          await tester.pump(const Duration(milliseconds: 100));
        }
        await tester.tap(find.byTooltip('更多'));
        await tester.pumpAndSettle();
        await tester.ensureVisible(find.text('深度拆书报告'));
        await tester.tap(find.text('深度拆书报告'));
        await until(
          tester,
          () async =>
              find.byType(ReportsPage).evaluate().isNotEmpty &&
              find.byType(ListView).evaluate().isNotEmpty,
        );
        final controller = tester
            .widget<ReportsPage>(find.byType(ReportsPage))
            .controller;
        final prepare = find.widgetWithText(FilledButton, '准备报告（不请求 AI）');
        await reveal(tester, prepare);
        await tester.tap(prepare);
        await until(
          tester,
          () async => find.textContaining('报告 #1 · 已暂停').evaluate().isNotEmpty,
        );
        expect(calls.length, analysisCalls);
        final report = (await store.reports(book)).single,
            progress = await store.reportProgress(
              (await store.reports(book)).single.id,
            );
        expect(progress.materials, 5);
        expect(progress.nodes, 3);
        final generate = find.widgetWithText(FilledButton, '开始／手动继续');
        await reveal(tester, generate);
        await screenshot(capture, '${root.path}/report-ready.png');
        await tester.tap(generate);
        await until(
          tester,
          () async => (await store.report(report.id))?.status == 'complete',
        );
        await tester.pumpAndSettle();
        final results = find.widgetWithText(TextButton, '查看报告与导出');
        await reveal(tester, results);
        await tester.tap(results);
        await until(
          tester,
          () async => find.text('导出 PDF').evaluate().isNotEmpty,
        );
        await tester.pumpAndSettle();
        await screenshot(capture, '${root.path}/report-complete.png');
        final work = Directory('${root.path}/exports'),
            complete = (await store.report(report.id))!;
        final snapshot = await snapshotReport(
          controller,
          complete,
          work,
          details: true,
          pdf: true,
        );
        final markdown = await ReportExportJob().run(
          snapshot,
          File('${work.path}/deep-report.md'),
          pdf: false,
        );
        final pdf = await ReportExportJob().run(
          snapshot,
          File('${work.path}/deep-report.pdf'),
          pdf: true,
        );
        expect(await markdown.readAsString(), isNot(contains('终幕秘密')));
        expect(await pdf.length(), greaterThan(10000));
        Navigator.of(tester.element(find.byType(ReportResultsPage))).pop();
        await tester.pumpAndSettle();
        Navigator.of(tester.element(find.byType(ReportsPage))).pop();
        await tester.pumpAndSettle();
        await tester.tap(find.byTooltip('更多'));
        await tester.pumpAndSettle();
        await tester.ensureVisible(find.text('整书聊天'));
        await tester.tap(find.text('整书聊天'));
        await tester.pumpAndSettle();
        final chat = tester.widget<BookChatPage>(find.byType(BookChatPage));
        await reveal(tester, find.byType(TextField));
        await tester.enterText(find.byType(TextField), '银狐为什么在桥边等候？');
        final send = find.widgetWithText(FilledButton, '开始新话题');
        await reveal(tester, send);
        await tester.tap(send);
        await until(
          tester,
          () async => chat.session.current?.status == 'complete',
        );
        await tester.pumpAndSettle();
        final answer = chat.session.current!;
        expect(answer.wholeBookChat, true);
        expect(answer.materials, isNotEmpty);
        expect(answer.recallSources.every((s) => s.end <= position), true);
        expect(answer.materials.every((m) => m.source.end <= position), true);
        await screenshot(capture, '${root.path}/book-chat.png');
        final discuss = find.widgetWithText(TextButton, '追问 / 继续讨论');
        await reveal(tester, discuss);
        await tester.tap(discuss);
        await until(
          tester,
          () async => find.byType(CompanionTopicPage).evaluate().isNotEmpty,
        );
        await tester.enterText(
          find.byKey(const ValueKey('follow-up-input')),
          '银狐之前和谁见过面？',
        );
        await tester.tap(find.widgetWithText(FilledButton, '发送追问'));
        await until(
          tester,
          () async =>
              chat.session.current?.replyTo == answer.id &&
              chat.session.current?.status == 'complete',
        );
        await tester.pumpAndSettle();
        await screenshot(capture, '${root.path}/book-chat-follow-up.png');
        final reply = chat.session.current!;
        expect(reply.wholeBookChat, true);
        expect(reply.profile.model, 'native-chat');
        expect(reply.contextIds, contains(answer.id));
        final archive = await LibraryBackup(
          store,
          root,
          root,
        ).create(Directory('${root.path}/backup'));
        final preview = await LibraryBackup(store, root, root).inspect(archive);
        expect(preview.metadata['schema'], 18);
        final restored = ReaderStore(
          File('${preview.directory}/reader.sqlite'),
        );
        try {
          await AiRepository(restored).recoverInterrupted();
          expect((await restored.report(report.id))!.status, 'complete');
          expect(
            (await AiRepository(restored).byId(reply.id))!.materials,
            isNotEmpty,
          );
          expect(
            (await AiRepository(restored).byId(reply.id))!.wholeBookChat,
            true,
          );
          expect((await restored.reportProgress(report.id)).complete, 3);
          expect(
            await restored.customSelect('PRAGMA foreign_key_check').get(),
            isEmpty,
          );
        } finally {
          await restored.close();
        }
        final reportCalls = calls
                .where((c) => c['model'] == 'native-report')
                .length,
            chatCalls = calls.where((c) => c['model'] == 'native-chat').length;
        expect(reportCalls, 3);
        expect(chatCalls, 2);
        for (final call in calls.where(
          (c) => c['model'] != 'native-analysis',
        )) {
          expect(jsonEncode(call), isNot(contains('终幕秘密')));
        }
        expect(
          await store.readRanges(book, text.length - 4, text.length),
          isEmpty,
        );
        expect((await sha256.bind(original.openRead()).first).toString(), hash);
        await File('${root.path}/evidence.json').writeAsString(
          const JsonEncoder.withIndent('  ').convert({
            'schema': 18,
            'realApiCalls': 0,
            'mockCalls': calls,
            'analysisCalls': analysisCalls,
            'reportCalls': reportCalls,
            'chatCalls': chatCalls,
            'bookId': book,
            'reportId': report.id,
            'answerId': answer.id,
            'replyId': reply.id,
            'sourceHash': hash,
            'sourceUnits': text.length,
            'readSeedEnd': position,
            'unreadTailPreserved': true,
            'backup': archive.path,
            'restored': preview.directory,
            'pdf': pdf.path,
            'markdown': markdown.path,
            'mode': 'Windows Profile software rendering; synthetic preseeded read ranges, no physical Android proof',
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
