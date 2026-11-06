import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:bandu_reader/ai/key_vault.dart';
import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/main.dart';
import 'package:bandu_reader/ui/epub_surface.dart';
import 'package:bandu_reader/ui/explanation_view.dart';
import 'package:bandu_reader/ui/companion_topic.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets(
    'OS vault + real DeepSeek selection explanation + retained regeneration',
    (tester) async {
      const output = String.fromEnvironment('BANDU_TEST_OUTPUT');
      const credential = String.fromEnvironment('BANDU_AI_CREDENTIAL_FILE');
      expect(
        credential,
        isNotEmpty,
        reason: 'Provide encrypted test credential file, never the key in dart-defines',
      );
      final root = await (await Directory(output).create(recursive: true))
          .createTemp('ai-v06-');
      final vault = SystemKeyVault(Directory('${root.path}/secrets'));
      final store = ReaderStore(File('${root.path}/reader.sqlite'));
      final repository = AiRepository(store);
      final capture = GlobalKey();
      var peak = ProcessInfo.currentRss;
      final sampling = Timer.periodic(const Duration(milliseconds: 50), (_) {
        if (ProcessInfo.currentRss > peak) peak = ProcessInfo.currentRss;
      });
      try {
        await vault.write('roundtrip', 'synthetic-vault-check');
        expect(await vault.read('roundtrip'), 'synthetic-vault-check');
        final raw = await File('${root.path}/secrets/roundtrip.secret')
            .readAsString();
        expect(raw, startsWith('win1:'));
        expect(raw, isNot(contains('synthetic-vault-check')));
        await vault.delete('roundtrip');
        expect(await vault.read('roundtrip'), isNull);
        await vault.directory.create(recursive: true);
        await File(credential).copy('${vault.directory.path}/deepseek.secret');
        expect((await vault.read('deepseek'))?.isNotEmpty, true);
        const profile = ApiProfile(
          id: 'deepseek',
          name: 'DeepSeek 实测',
          baseUrl: 'https://api.deepseek.com',
          model: 'deepseek-v4-flash',
          isDefault: true,
          maxTokens: 256,
          retries: 0,
        );
        await repository.saveProfile(profile);
        final id = await store.addBook('原创伴读测试', 'synthetic.txt');
        const text =
            '小鹿看见河水上涨，便把树枝拖到岸边，招呼还在草地上玩耍的同伴先离开。\n\n'
            '它站在岸边，回头确认同伴都听见了提醒。\n\n';
        await store.addBlocks(id, [const TextBlock(0, 0, text)]);
        await store.setState(id, 'ready');
        await repository.saveSettings(
          id,
          const CompanionSettings(profileId: 'deepseek', length: '简短'),
        );
        await tester.pumpWidget(
          RepaintBoundary(
            key: capture,
            child: BanduApp(
              store: store,
              library: Directory('${root.path}/originals'),
              vault: vault,
            ),
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('原创伴读测试'));
        await tester.pumpAndSettle();
        for (
          var i = 0;
          i < 100 && find.byType(EpubSurface).evaluate().isEmpty;
          i++
        ) {
          await tester.pump(const Duration(milliseconds: 50));
        }
        final body = tester.state<EpubSurfaceState>(
          find.byType(EpubSurface).first,
        );
        const from = 0, to = 32;
        final gesture = await tester.startGesture(
          body.pointForSource(from)! + const Offset(0, 10),
          kind: ui.PointerDeviceKind.mouse,
        );
        await tester.pump(const Duration(milliseconds: 40));
        await gesture.moveTo(body.pointForSource(to)! + const Offset(0, 10));
        await tester.pump();
        await gesture.up();
        await tester.pumpAndSettle();
        expect(find.text('原文 [$from, $to)'), findsOneWidget);
        await tester.tap(find.text('解释选文'));
        var sawStreaming = false;
        for (var i = 0; i < 600; i++) {
          await tester.pump(const Duration(milliseconds: 100));
          final values = tester.widgetList<ExplanationView>(
            find.byType(ExplanationView),
          );
          if (values.isNotEmpty) {
            final value = values.first.value;
            if (value.content.isNotEmpty && value.status == 'running') {
              sawStreaming = true;
            }
            if (value.status != 'running') break;
          }
        }
        await tester.pumpAndSettle();
        final first = (await repository.history(id)).single;
        expect(first.status, 'complete', reason: first.error);
        expect(first.content, isNotEmpty);
        expect(first.source.text, text.substring(from, to));
        expect(first.usage, greaterThan(0));
        await _capture(tester, capture, '${root.path}/streaming-result.png');
        final regenerate = find.text('重新生成 · 保留此版本');
        await tester.ensureVisible(regenerate);
        await tester.tap(regenerate);
        for (var i = 0; i < 600; i++) {
          await tester.pump(const Duration(milliseconds: 100));
          final rows = await repository.history(id);
          if (rows.length == 2 && rows.first.status != 'running') break;
        }
        final versions = await repository.history(id);
        expect(versions.length, 2);
        expect(versions.first.status, 'complete', reason: versions.first.error);
        expect(versions.first.parentId, first.id);
        expect(versions.last.content, first.content);
        final discuss = find.text('追问 / 继续讨论');
        await tester.ensureVisible(discuss);
        await tester.pumpAndSettle();
        await tester.tap(discuss);
        await tester.pumpAndSettle();
        expect(find.byType(CompanionTopicPage), findsOneWidget);
        const question = '为什么说它有警觉性？请只依据选文。';
        // Profile mode rejects the test keyboard's default client id (-1).
        // Register the framework's test input channel before focusing the field.
        tester.testTextInput.register();
        await tester.enterText(
          find.byKey(const ValueKey('follow-up-input')),
          question,
        );
        await tester.pump();
        expect(
          tester
              .widget<TextField>(find.byKey(const ValueKey('follow-up-input')))
              .controller!
              .text,
          question,
        );
        await tester.tap(find.text('发送追问'));
        for (var i = 0; i < 600; i++) {
          await tester.pump(const Duration(milliseconds: 100));
          final rows = await repository.history(id);
          if (rows.length == 3 &&
              rows.first.status != 'queued' &&
              rows.first.status != 'running') {
            break;
          }
        }
        final withReply = await repository.history(id);
        expect(withReply.length, 3);
        expect(
          withReply.first.status,
          'complete',
          reason: withReply.first.error,
        );
        expect(withReply.first.question, question);
        expect(withReply.first.replyTo, versions.first.id);
        expect(withReply.first.contextIds, [versions.first.id]);
        expect(withReply.first.topic, first.id);
        await tester.pumpAndSettle();
        await _capture(tester, capture, '${root.path}/follow-up.png');
        await tester.pageBack();
        await tester.pumpAndSettle();
        await tester.tap(find.byTooltip('解释历史'));
        await tester.pumpAndSettle();
        await _capture(tester, capture, '${root.path}/history.png');
        expect(tester.takeException(), isNull);
        await File('${root.path}/report.json').writeAsString(
          const JsonEncoder.withIndent('  ').convert({
            'verified': true,
            'model': profile.model,
            'nativeVaultRoundtrip': true,
            'streamingVisible': sawStreaming,
            'versionsRetained': versions.length,
            'sourceStart': from,
            'sourceEnd': to,
            'followUpVerified': true,
            'followUpContextIds': withReply.first.contextIds,
            'usage': withReply.map((v) => v.usage).toList(),
            'rssPeakMiB': peak / 1048576,
          }),
        );
      } finally {
        tester.testTextInput.unregister();
        sampling.cancel();
        await tester.pumpWidget(const SizedBox.shrink());
        await vault.delete('deepseek');
        await store.close();
      }
    },
  );
}

Future<void> _capture(WidgetTester tester, GlobalKey key, String path) async {
  await tester.pump();
  final boundary =
      key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
  final image = await boundary.toImage(pixelRatio: 1);
  final bytes = (await image.toByteData(format: ui.ImageByteFormat.png))!;
  await File(path).writeAsBytes(bytes.buffer.asUint8List());
  image.dispose();
}
