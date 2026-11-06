import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/ai/chat_client.dart';
import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/pricing.dart';
import 'package:bandu_reader/ai/reported_token_usage.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/ai/task_routes.dart';
import 'package:bandu_reader/ai/usage_tracked_request.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/library_backup.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/ui/ai_usage_page.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import '../test/helpers/reveal_control.dart';
import 'analysis_reader_test.dart' show until, screenshot;

class _Response extends ChatRequest {
  @override
  Stream<ChatEvent> stream(
    ApiProfile profile,
    String key,
    List<Map<String, String>> messages, {
    Uri? testEndpoint,
  }) async* {
    yield const ChatEvent(
      text: '本地模拟回答',
      usage: 120,
      finish: 'stop',
      tokenUsage: ReportedTokenUsage(input: 100, output: 20, cachedInput: 60),
    );
  }
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  WidgetController.hitTestWarningShouldBeFatal = true;
  testWidgets(
    'native usage keeps currencies, unknown legacy counts and immutable request prices',
    (tester) async {
      const output = String.fromEnvironment('BANDU_TEST_OUTPUT');
      final root = await Directory(output).createTemp('usage-costs-v033-'),
          capture = GlobalKey();
      final original = File('${root.path}/originals/book.txt');
      await original.parent.create(recursive: true);
      await original.writeAsString('合成测试原文，未向外部接口提交。');
      final sourceHash = (await sha256.bind(original.openRead()).first)
          .toString();
      final store = ReaderStore(File('${root.path}/reader.sqlite'));
      try {
        final book = await store.addBook('费用原生样本', original.path);
        await store.addBlocks(book, [
          const TextBlock(0, 0, '合成测试原文，未向外部接口提交。'),
        ]);
        await store.setState(book, 'ready');
        final ai = AiRepository(store);
        final legacy = await store.beginUsageAttempt(
          bookId: book,
          callId: 'old',
          attempt: 1,
          task: 'explanation',
          profileId: 'p',
          profileName: '历史接口',
          model: 'm',
          inputBytes: 12,
          messageCount: 1,
          outputLimit: 128,
        );
        await store.updateUsageAttempt(
          legacy,
          outputBytes: 6,
          reportedTotal: 13,
          state: 'complete',
        );
        for (final currency in ['CNY', 'USD']) {
          final profile = ApiProfile(
            id: 'p',
            name: '原生费用接口',
            baseUrl: 'https://example.invalid',
            model: 'm',
            pricing: ApiPricing(
              model: 'm',
              currency: currency,
              inputMicroPerMillion: 2000000,
              outputMicroPerMillion: 3000000,
            ),
          );
          await ai.saveProfile(profile);
          final request = UsageTrackedRequest(
            _Response(),
            store: store,
            bookId: book,
            task: AiTask.explanation,
          );
          await request.stream(profile, 'synthetic-only', [
            {'role': 'user', 'content': '合成请求，不联网'},
          ]).toList();
        }
        await tester.pumpWidget(
          RepaintBoundary(
            key: capture,
            child: MaterialApp(
              home: AiUsagePage(store: store, bookId: book),
            ),
          ),
        );
        await until(
          tester,
          () async => find.text('接口报告 253 token').evaluate().isNotEmpty,
        );
        await tester.pumpAndSettle();
        expect(find.text('按保存单价估算 0.000260 CNY · 1 次尝试'), findsOneWidget);
        expect(find.text('按保存单价估算 0.000260 USD · 1 次尝试'), findsOneWidget);
        expect(find.text('1 次单价或用量统计不完整／不一致，未计入金额'), findsOneWidget);
        await screenshot(capture, '${root.path}/currency-summary.png');
        final row = find.byKey(const ValueKey('usage-row-2'));
        await revealControl(tester, row);
        expect(
          find.descendant(
            of: row,
            matching: find.text('接口输入 100 · 输出 20 token'),
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: row,
            matching: find.text('其中缓存输入 60 token（已包含在输入中）'),
          ),
          findsOneWidget,
        );
        await screenshot(capture, '${root.path}/reported-counts.png');
        await ai.saveProfile(
          const ApiProfile(
            id: 'p',
            name: '已改价的接口',
            baseUrl: 'https://example.invalid',
            model: 'm',
            pricing: ApiPricing(
              model: 'm',
              currency: 'USD',
              inputMicroPerMillion: 999000000,
              outputMicroPerMillion: 999000000,
            ),
          ),
        );
        await tester.tap(find.byTooltip('刷新用量'));
        await until(
          tester,
          () async => find.byType(LinearProgressIndicator).evaluate().isEmpty,
        );
        await tester.pumpAndSettle();
        final summary = find.byKey(const ValueKey('usage-summary'));
        await revealControl(tester, summary);
        expect(find.text('按保存单价估算 0.000260 CNY · 1 次尝试'), findsOneWidget);
        expect(find.text('按保存单价估算 0.000260 USD · 1 次尝试'), findsOneWidget);
        await screenshot(
          capture,
          '${root.path}/history-after-price-change.png',
        );
        final costs = await store.usageCosts();
        expect(costs.pricedAttempts, 2);
        final backup = LibraryBackup(store, root, root);
        final archive = await backup.create(
          Directory('${root.path}/.maintenance/backup'),
        );
        final preview = await backup.inspect(archive);
        final restored = ReaderStore(
          File('${preview.directory}/reader.sqlite'),
        );
        try {
          expect(
            (await restored.usageCosts()).currencies.map(
              (c) => c.amount.display,
            ),
            ['0.000260 CNY', '0.000260 USD'],
          );
          expect((await restored.usageAttempts()).last.reportedInput, isNull);
        } finally {
          await restored.close();
        }
        expect(
          (await sha256.bind(original.openRead()).first).toString(),
          sourceHash,
        );
        expect(
          await store.readRanges(book, 0, '合成测试原文，未向外部接口提交。'.length),
          isEmpty,
        );
        await File('${root.path}/result.json').writeAsString(
          jsonEncode({
            'version': '0.33.0',
            'schema': 20,
            'sourceSha256': sourceHash,
            'realApiRequests': 0,
            'simulatedGenerationRequests': 2,
            'attempts': 3,
            'providerTotal': 253,
            'providerInput': 200,
            'providerOutput': 40,
            'pricedAttempts': 2,
            'unknownPriceOrSplitAttempts': 1,
            'currencies': costs.currencies
                .map((c) => c.amount.display)
                .toList(),
            'historicalPricesPreserved': true,
            'backupPreserved': true,
            'legacyMissingCountsPreserved': true,
            'noReadPermissionAdded': true,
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
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
        await store.close();
      }
    },
  );
}
