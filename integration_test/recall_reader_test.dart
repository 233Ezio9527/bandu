import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:bandu_reader/ai/chat_client.dart';
import 'package:bandu_reader/ai/key_vault.dart';
import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/core/ingest_worker.dart';
import 'package:bandu_reader/core/read_scope.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/main.dart';
import 'package:bandu_reader/ui/read_recall.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

class _Vault implements KeyVault {
  @override
  Future<String?> read(String id) async => 'local-test-only';
  @override
  Future<void> write(String id, String value) async {}
  @override
  Future<void> delete(String id) async {}
}

class _ProbeRequest extends ChatRequest {
  _ProbeRequest(this.capture, this.live);
  final void Function(List<Map<String, String>>) capture;
  final bool live;
  final _delegate = ChatRequest();
  @override
  Stream<ChatEvent> stream(
    ApiProfile profile,
    String key,
    List<Map<String, String>> messages, {
    Uri? testEndpoint,
  }) async* {
    capture(messages);
    if (live) {
      yield* _delegate.stream(profile, key, messages);
    } else {
      yield const ChatEvent(
        text: '## 回顾\n\n林舟曾把**铜钥匙**交给银狐保管，依据 R1。\n\n这段资料来自实际已读片段。',
      );
      yield const ChatEvent(finish: 'stop');
    }
  }

  @override
  void cancel() {
    super.cancel();
    _delegate.cancel();
  }
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets(
    '20M book: local recall, live grounded answer, citations, source jump and regular-weight chips',
    (tester) async {
      const output = String.fromEnvironment('BANDU_TEST_OUTPUT');
      const fixture = String.fromEnvironment('BANDU_LARGE_FIXTURE');
      const credential = String.fromEnvironment('BANDU_AI_CREDENTIAL_FILE');
      final live = credential.isNotEmpty;
      final scratch = await (await Directory(output).create(recursive: true))
          .createTemp('recall-v08-');
      final store = ReaderStore(File('${scratch.path}/reader.sqlite'));
      final repository = AiRepository(store);
      final vault = SystemKeyVault(Directory('${scratch.path}/secrets'));
      final capture = GlobalKey();
      final sent = <List<Map<String, String>>>[];
      try {
        const facts = '林舟是守桥的抄写员。他把铜钥匙交给银狐保管，约定三声钟响后回来。\n\n';
        final prefix = facts + ('这是过渡段落，尚未阅读。\n\n' * 700);
        const current = '林舟又来到石桥。面对眼前这只银狐，他为何放心？\n\n';
        final novel = File('${scratch.path}/original-20m.txt');
        final sink = novel.openWrite();
        sink.write(prefix + current);
        await sink.addStream(File(fixture).openRead());
        await sink.close();
        final book = await store.addBook('2000 万字 · 已读前文验证', novel.path);
        await IngestJob().run(
          novel.path,
          (blocks) => store.addBlocks(book, blocks),
          (_) {},
        );
        await store.setState(book, 'ready');
        await store.markRead(book, [const SourceRange(0, facts.length)]);
        await store.saveReadingState(book, ReadingState(offset: prefix.length));
        await repository.saveProfile(
          ApiProfile(
            id: 'deepseek',
            name: live ? 'DeepSeek 实测' : '本地模拟流',
            baseUrl: 'https://api.deepseek.com',
            model: live ? 'deepseek-v4-flash' : 'local-layout-test',
            isDefault: true,
            maxTokens: 256,
          ),
        );
        await repository.saveSettings(
          book,
          const CompanionSettings(
            profileId: 'deepseek',
            intents: ['回顾前文'],
            length: '简短',
            prompt: '重点回答林舟此前把什么交给谁保管，用两三句话回答并标注资料编号；缺少依据时直接说明。',
          ),
        );
        if (live) {
          await vault.directory.create(recursive: true);
          await File(credential)
              .copy('${vault.directory.path}/deepseek.secret');
        }
        await tester.pumpWidget(
          RepaintBoundary(
            key: capture,
            child: BanduApp(
              store: store,
              library: Directory('${scratch.path}/originals'),
              vault: live ? vault : _Vault(),
              requestFactory: () =>
                  _ProbeRequest(sent.add, live && sent.isEmpty),
            ),
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('2000 万字 · 已读前文验证'));
        await tester.pumpAndSettle();
        await tester.pump(const Duration(seconds: 3));
        await tester.pump();
        expect((await store.books()).single.units, greaterThan(20000000));
        await tester.tap(find.byTooltip('已读前文 / 已读管理'));
        await tester.pumpAndSettle();
        expect(find.byType(ReadRecallPage), findsOneWidget);
        tester.testTextInput.register();
        await tester.enterText(
          find.byKey(const ValueKey('recall-query')),
          '林舟',
        );
        await tester.tap(find.text('查找已读前文'));
        await tester.pumpAndSettle();
        expect(find.text('AI 回顾这段'), findsOneWidget);
        expect(sent, isEmpty);
        await _capture(capture, '${scratch.path}/local-recall.png');
        await tester.pageBack();
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey('explain-visible')));
        for (var i = 0; i < 1200; i++) {
          await tester.pump(const Duration(milliseconds: 100));
          final rows = await repository.history(book);
          if (rows.isNotEmpty && rows.first.status != 'running') break;
        }
        await tester.pumpAndSettle();
        final root = (await repository.history(book)).single;
        await _capture(capture, '${scratch.path}/grounded-answer.png');
        expect(root.status, isIn(['complete', 'limited']), reason: root.error);
        expect(root.recallSources.length, 1);
        expect(root.recallSources.single.text, facts);
        expect(root.source.start, greaterThan(facts.length));
        expect(root.source.text, isNot(contains('铜钥匙')));
        expect(jsonEncode(sent.single), contains('铜钥匙'));
        expect(root.content, contains('钥匙'));
        expect(root.content, contains('银狐'));
        final sources = find.text('本次附带 1 段已读资料 · 查看出处');
        await tester.ensureVisible(sources);
        await tester.pumpAndSettle();
        await tester.tap(sources);
        await tester.pumpAndSettle();
        final jump = find.text('回到这段原文');
        await tester.ensureVisible(jump);
        await tester.pumpAndSettle();
        await tester.tap(jump);
        await tester.pumpAndSettle();
        expect(find.text('原文 [0, ${facts.length})'), findsOneWidget);
        await _capture(capture, '${scratch.path}/source-jump.png');
        await tester.tap(find.byTooltip('本书伴读设置'));
        await tester.pumpAndSettle();
        await tester.scrollUntilVisible(
          find.text('延伸程度'),
          180,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.pumpAndSettle();
        for (final chip in tester.widgetList<ChoiceChip>(
          find.byType(ChoiceChip),
        )) {
          expect(chip.labelStyle!.fontWeight, FontWeight.w400);
        }
        await _capture(capture, '${scratch.path}/settings-weight.png');
        expect(tester.takeException(), isNull);
        final chunks = await store
            .customSelect(
              'SELECT COUNT(*) AS n FROM recall_chunks WHERE book_id=$book',
            )
            .getSingle();
        await File('${scratch.path}/report.json').writeAsString(
          const JsonEncoder.withIndent('  ').convert({
            'verified': true,
            'liveApi': live,
            'model': root.profile.model,
            'usage': root.usage,
            'attempts': root.attempts,
            'units': (await store.books()).single.units,
            'readFactsStart': 0,
            'readFactsEnd': facts.length,
            'sourceStart': root.source.start,
            'sourceEnd': root.source.end,
            'recallSources': root.recallSources
                .map((s) => [s.start, s.end])
                .toList(),
            'answerUsesReadFacts': true,
            'localSearchApiCalls': 0,
              'logicalApiRequests': live ? sent.length : 0,
              'apiAttempts': live ? root.attempts : 0,
            'indexedChunks': chunks.read<int>('n'),
            'sourceJumpVerified': true,
            'chipWeight': 400,
            'rssMiB': ProcessInfo.currentRss / 1048576,
            'peakRssMiB': ProcessInfo.maxRss / 1048576,
            'mode': 'Windows Profile software rendering',
          }),
        );
      } finally {
        tester.testTextInput.unregister();
        await tester.pumpWidget(const SizedBox.shrink());
        if (live) await vault.delete('deepseek');
        await store.close();
      }
    },
  );
}

Future<void> _capture(GlobalKey key, String path) async {
  final boundary =
      key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
  final image = await boundary.toImage(pixelRatio: 1);
  final bytes = (await image.toByteData(format: ui.ImageByteFormat.png))!;
  await File(path).writeAsBytes(bytes.buffer.asUint8List());
  image.dispose();
}
