import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/ai/chat_client.dart';
import 'package:bandu_reader/ai/key_vault.dart';
import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/core/epub_source.dart';
import 'package:bandu_reader/core/read_scope.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/main.dart';
import 'package:bandu_reader/ui/ai_markdown.dart';
import 'package:bandu_reader/ui/analysis_page.dart';
import 'package:bandu_reader/ui/epub_surface.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import '../test/long_ai_markdown_test.dart' show longAnswer;
import 'analysis_reader_test.dart' show until, screenshot;

class _Vault implements KeyVault {
  @override
  Future<String?> read(String id) async => 'offline-native-only';
  @override
  Future<void> write(String id, String value) async {}
  @override
  Future<void> delete(String id) async {}
}

class _Reply extends ChatRequest {
  _Reply(this.calls);
  final List<Map<String, Object?>> calls;
  @override
  Stream<ChatEvent> stream(
    ApiProfile profile,
    String key,
    List<Map<String, String>> messages, {
    Uri? testEndpoint,
  }) async* {
    expectSync(key, 'offline-native-only');
    calls.add({
      'atMs': DateTime.now().millisecondsSinceEpoch,
      'input': jsonDecode(messages.last['content']!),
    });
    yield ChatEvent(
      text: jsonEncode({'summary': '本地模拟的已读资料。', 'facts': []}),
      usage: 17,
      finish: 'stop',
    );
  }
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  WidgetController.hitTestWarningShouldBeFatal = true;
  testWidgets(
    'native real-clock as-read pause, scroll reset and long-answer latest action',
    (tester) async {
      const output = String.fromEnvironment('BANDU_TEST_OUTPUT');
      final root = await Directory(output).createTemp('as-read-v028-'),
          capture = GlobalKey();
      final store = ReaderStore(File('${root.path}/reader.sqlite'));
      final original = File('${root.path}/originals/book.txt');
      final calls = <Map<String, Object?>>[];
      var trackScroll = false, lastMovementMs = 0;
      final text = '长章\n\n${'河边的旅人仍在观察旧地图。' * 500}未读结局秘密';
      await original.parent.create(recursive: true);
      await original.writeAsString(text);
      final originalHash = (await sha256.bind(original.openRead()).first)
          .toString();
      try {
        final book = await store.addBook('随阅读原生样本', original.path),
            assembler = BlockAssembler();
        await store.addBlocks(book, [
          ...assembler.add(text),
          ...assembler.finish(),
        ]);
        await store.addChapters(book, [ChapterEntry('长章', '', 0, text.length)]);
        await store.setState(book, 'ready');
        await store.markRead(book, [const SourceRange(0, 3000)]);
        await store.saveReadingState(book, const ReadingState(offset: 3000));
        await AiRepository(store).saveProfile(
          const ApiProfile(
            id: 'native',
            name: '本地无网络',
            baseUrl: 'https://example.invalid',
            model: 'mock-as-read',
            retries: 0,
            isDefault: true,
          ),
        );
        await tester.pumpWidget(
          RepaintBoundary(
            key: capture,
            child: NotificationListener<ScrollNotification>(
              onNotification: (notice) {
                if (trackScroll &&
                    (notice is ScrollStartNotification ||
                        notice is ScrollUpdateNotification ||
                        notice is ScrollEndNotification)) {
                  lastMovementMs = DateTime.now().millisecondsSinceEpoch;
                }
                return false;
              },
              child: BanduApp(
                store: store,
                library: original.parent,
                container: root,
                vault: _Vault(),
                requestFactory: () => _Reply(calls),
              ),
            ),
          ),
        );
        await until(
          tester,
          () async =>
              find.byKey(ValueKey('shelf-open-$book')).evaluate().isNotEmpty,
        );
        await tester.tap(find.byKey(ValueKey('shelf-open-$book')));
        await until(
          tester,
          () async => find.byType(EpubSurface).evaluate().isNotEmpty,
        );
        await tester.tap(find.byTooltip('更多'));
        await tester.pumpAndSettle();
        await tester.ensureVisible(find.text('本书小说解析'));
        await tester.tap(find.text('本书小说解析'));
        await until(
          tester,
          () async => find.byType(AnalysisPage).evaluate().isNotEmpty,
        );
        final page = tester.widget<AnalysisPage>(find.byType(AnalysisPage));
        final controller = page.controller;
        final job = await controller.prepare(
          await controller.estimate(book),
          mode: 'asRead',
        );
        await controller.start(job);
        final settingsWait = Stopwatch()..start();
        await tester.pump(const Duration(seconds: 12));
        settingsWait.stop();
        expect(settingsWait.elapsedMilliseconds, greaterThanOrEqualTo(11500));
        expect(
          calls,
          isEmpty,
          reason: 'opening analysis settings is not active reading',
        );
        await screenshot(capture, '${root.path}/waiting-in-settings.png');
        await tester.pageBack();
        await until(
          tester,
          () async => find.byType(EpubSurface).evaluate().isNotEmpty,
        );
        await tester.pump(const Duration(seconds: 5));
        expect(calls, isEmpty);
        trackScroll = true;
        await tester.drag(
          find.byKey(const ValueKey('chapter-scroll')),
          const Offset(0, -140),
        );
        await tester.pumpAndSettle();
        expect(lastMovementMs, greaterThan(0));
        await until(tester, () async => calls.isNotEmpty);
        trackScroll = false;
        final firstDelta = (calls.first['atMs'] as int) - lastMovementMs;
        expect(firstDelta, greaterThanOrEqualTo(9500));
        controller.pause();
        await controller.waitForIdle();
        expect(calls.length, inInclusiveRange(1, 64));
        expect(
          calls.every((c) => !jsonEncode(c['input']).contains('未读结局秘密')),
          true,
        );
        await screenshot(capture, '${root.path}/reader-after-idle.png');
        final theme = Theme.of(tester.element(find.byType(EpubSurface).first));
        await tester.pumpWidget(
          RepaintBoundary(
            key: capture,
            child: MaterialApp(
              theme: theme,
              home: Scaffold(
                appBar: AppBar(title: const Text('长回答回到最新验证')),
                body: SingleChildScrollView(
                  child: AiMarkdown(data: longAnswer(80)),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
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
        await tester.drag(scrollable, const Offset(0, 220));
        await tester.pumpAndSettle();
        await screenshot(capture, '${root.path}/long-answer-paused.png');
        await tester.tap(find.text('回到回答末尾'));
        await tester.pumpAndSettle();
        expect(find.text('段落 79', findRichText: true), findsOneWidget);
        expect(find.text('回到回答末尾'), findsNothing);
        await screenshot(capture, '${root.path}/long-answer-latest.png');
        expect(tester.takeException(), isNull);
        expect(
          (await sha256.bind(original.openRead()).first).toString(),
          originalHash,
        );
        await File('${root.path}/evidence.json').writeAsString(
          jsonEncode({
            'verified': true,
            'schema': store.schemaVersion,
            'realApiCalls': 0,
            'mockCalls': calls,
            'settingsWaitMs': settingsWait.elapsedMilliseconds,
            'afterLastMovementMs': firstDelta,
            'seededReadRange': [0, 3000],
            'job': job,
            'originalSha256': originalHash,
            'unreadTailNotSent': true,
            'latestActionVerified': true,
            'mode': 'Windows Profile software rendering with real timers',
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
        for (var i = 0; i < 5; i++) {
          await tester.pump(const Duration(milliseconds: 100));
        }
        await store.close();
      }
    },
  );
}
