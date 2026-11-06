import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/ai/chat_client.dart';
import 'package:bandu_reader/ai/key_vault.dart';
import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/core/text_filter_policy.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/main.dart';
import 'package:bandu_reader/ui/ai_markdown.dart';
import 'package:bandu_reader/ui/analysis_page.dart';
import 'package:bandu_reader/ui/import_analysis_prompt.dart';
import 'package:crypto/crypto.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import '../test/helpers/picker_stub.dart';
import '../test/long_ai_markdown_test.dart' show longAnswer;
import 'analysis_reader_test.dart' show until, screenshot;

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
  final List<Map<String, String>> calls;
  @override
  Stream<ChatEvent> stream(
    ApiProfile profile,
    String key,
    List<Map<String, String>> messages, {
    Uri? testEndpoint,
  }) async* {
    expect(key, 'native-offline-only');
    final data = jsonDecode(messages.last['content']!) as Map;
    calls.add({
      'packet': data['packet'] as String,
      'text': data['原文'] as String,
    });
    yield ChatEvent(
      text: jsonEncode({'summary': '本地模拟解析结果。', 'facts': []}),
      usage: 23,
      finish: 'stop',
    );
  }
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  WidgetController.hitTestWarningShouldBeFatal = true;
  testWidgets(
    'native import choice, revision reuse and complete long-answer scrolling',
    (tester) async {
      const output = String.fromEnvironment('BANDU_TEST_OUTPUT');
      final root = await Directory(output).createTemp('continuation-v027-');
      final store = ReaderStore(File('${root.path}/reader.sqlite'));
      final calls = <Map<String, String>>[], capture = GlobalKey();
      const first = '第一章 小桥\n\n银狐在桥边等待。广告文字\n\n';
      const text = '$first第二章 动物\n\n小鹿带着旧地图沿河行走。\n';
      FilePicker.platform = FixturePicker([
        PlatformFile(
          name: '原创原生样本.txt',
          size: utf8.encode(text).length,
          readStream: Stream.value(utf8.encode(text)),
        ),
      ]);
      try {
        await AiRepository(store).saveProfile(
          const ApiProfile(
            id: 'native',
            name: '无网络模拟',
            baseUrl: 'https://example.invalid',
            model: 'mock-v027',
            retries: 0,
            isDefault: true,
          ),
        );
        await tester.pumpWidget(
          RepaintBoundary(
            key: capture,
            child: BanduApp(
              store: store,
              library: Directory('${root.path}/originals'),
              container: root,
              vault: _Vault(),
              requestFactory: () => _Response(calls),
            ),
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('导入'));
        await until(
          tester,
          () async => find
              .byKey(const ValueKey('import-review-confirm'))
              .evaluate()
              .any((entry) => (entry.widget as FilledButton).onPressed != null),
        );
        expect(await store.books(), isEmpty);
        expect(calls, isEmpty);
        await tester.tap(find.byKey(const ValueKey('import-review-confirm')));
        await until(
          tester,
          () async =>
              find.byType(ImportAnalysisPrompt).evaluate().isNotEmpty &&
              (await store.chapters((await store.books()).single.id)).length ==
                  2,
        );
        await tester.tap(find.text('选择解析方式'));
        await until(
          tester,
          () async => find.text('选择本书解析方式').evaluate().isNotEmpty,
        );
        await tester.pumpAndSettle();
        await screenshot(capture, '${root.path}/import-choice.png');
        await tester.tap(find.text('全文预解析'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('保存并查看估算设置'));
        await until(
          tester,
          () async => find.byType(AnalysisPage).evaluate().isNotEmpty,
        );
        await tester.pumpAndSettle();
        await screenshot(capture, '${root.path}/analysis-setup.png');
        expect(calls, isEmpty);
        final book = (await store.books()).single;
        final original = File(book.path);
        expect(await original.readAsString(), text);
        final sourceHash = (await sha256.bind(original.openRead()).first)
            .toString();
        final beforeRead = await store.readRanges(book.id, 0, text.length);
        final controller = tester
            .widget<AnalysisPage>(find.byType(AnalysisPage))
            .controller;
        final firstJob = await controller.prepare(
          await controller.estimate(book.id),
          mode: 'full',
        );
        expect(calls, isEmpty);
        await controller.start(firstJob);
        expect(calls, hasLength(2));
        await store.saveTextFilters(book.id, [const TextFilterRule('广告文字')]);
        expect(calls, hasLength(2));
        final nextJob = await controller.prepare(
          await controller.estimate(book.id),
          mode: 'full',
        );
        await controller.start(nextJob);
        expect(calls, hasLength(3));
        expect(calls.last['packet'], calls.first['packet']);
        expect(calls.last['text'], isNot(contains('广告文字')));
        expect((await store.analysisProgress(nextJob)).complete, 2);
        expect(
          (await store.usageTotals(
            filter: AiUsageFilter(analysisJobId: nextJob),
          )).attempts,
          1,
        );
        expect(await store.readRanges(book.id, 0, text.length), beforeRead);
        expect(
          (await sha256.bind(original.openRead()).first).toString(),
          sourceHash,
        );
        final theme = Theme.of(tester.element(find.byType(AnalysisPage)));
        await tester.pumpWidget(
          RepaintBoundary(
            key: capture,
            child: MaterialApp(
              theme: theme,
              home: Scaffold(
                appBar: AppBar(title: const Text('长回答原生滚动验证')),
                body: SingleChildScrollView(
                  child: AiMarkdown(data: longAnswer(80)),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        await screenshot(capture, '${root.path}/long-answer-top.png');
        final scrollable = find
            .descendant(
              of: find.byType(AiMarkdown),
              matching: find.byType(Scrollable),
            )
            .first;
        await tester.scrollUntilVisible(
          find.text('段落 79', findRichText: true),
          400,
          scrollable: scrollable,
          maxScrolls: 100,
        );
        await tester.pumpAndSettle();
        await screenshot(capture, '${root.path}/long-answer-tail.png');
        expect(tester.takeException(), isNull);
        await File('${root.path}/evidence.json').writeAsString(
          jsonEncode({
            'verified': true,
            'schema': store.schemaVersion,
            'realApiCalls': 0,
            'mockCalls': calls,
            'reportedMockTokens': 69,
            'sourceHash': sourceHash,
            'oldJob': firstJob,
            'newJob': nextJob,
            'onlyChangedPacketRequested': true,
            'readRangesPreserved': true,
            'readBefore': [
              for (final r in beforeRead) [r.start, r.end],
            ],
            'importChoiceAndEstimationOffline': true,
            'longAnswerReachedFinalHeading': 79,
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
        FilePicker.platform = FixturePicker(const []);
        await tester.pumpWidget(const SizedBox.shrink());
        for (var i = 0; i < 5; i++) {
          await tester.pump(const Duration(milliseconds: 100));
        }
        await store.close();
      }
    },
  );
}
