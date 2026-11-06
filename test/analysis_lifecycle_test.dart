import 'dart:async';
import 'dart:io';

import 'package:bandu_reader/ai/chat_client.dart';
import 'package:bandu_reader/ai/key_vault.dart';
import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/main.dart';
import 'package:bandu_reader/ui/analysis_page.dart';
import 'package:bandu_reader/ui/epub_surface.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'helpers/real_ui_wait.dart';

class _Vault implements KeyVault {
  @override
  Future<String?> read(String id) async => 'offline-only';
  @override
  Future<void> write(String id, String value) async {}
  @override
  Future<void> delete(String id) async {}
}

class _Hold extends ChatRequest {
  _Hold(this.gate, this.started);
  final Completer<void> gate;
  final void Function() started;
  @override
  Stream<ChatEvent> stream(
    ApiProfile profile,
    String key,
    List<Map<String, String>> messages, {
    Uri? testEndpoint,
  }) async* {
    started();
    yield const ChatEvent(text: '{');
    await gate.future;
    yield const ChatEvent(
      text: '"summary":"离线摘要","facts":[]}',
      usage: 27,
      finish: 'stop',
    );
  }
}

void main() {
  for (final platform in [TargetPlatform.android, TargetPlatform.windows]) {
    testWidgets(
      'analysis lifecycle policy pauses Android and keeps Windows current request at $platform',
      (tester) async {
        final store = ReaderStore.forTest(NativeDatabase.memory()),
            gate = Completer<void>();
        var calls = 0;
        late _Hold request;
        final book = (await tester.runAsync(() async {
          final id = await store.addBook('后台解析测试', '/mock.txt');
          await store.addBlocks(id, [const TextBlock(0, 0, '银狐沿着河岸行走。')]);
          await store.setState(id, 'ready');
          await AiRepository(store).saveProfile(
            const ApiProfile(
              id: 'p',
              name: '离线',
              baseUrl: 'https://example.invalid',
              model: 'mock',
              isDefault: true,
            ),
          );
          return id;
        }))!;
        await tester.pumpWidget(
          BanduApp(
            store: store,
            library: Directory.systemTemp,
            platform: platform,
            vault: _Vault(),
            requestFactory: () => request = _Hold(gate, () => calls++),
          ),
        );
        await waitForRealUi(
          tester,
          () => find.text('后台解析测试').evaluate().isNotEmpty,
        );
        await tester.tap(find.text('后台解析测试'));
        await waitForRealUi(
          tester,
          () => find.byType(EpubSurface).evaluate().isNotEmpty,
        );
        tester
            .widget<PopupMenuButton<String>>(
              find.byType(PopupMenuButton<String>).first,
            )
            .onSelected!('analysis');
        await waitForRealUi(
          tester,
          () =>
              find.byType(AnalysisPage).evaluate().isNotEmpty &&
              find.byType(ListView).evaluate().isNotEmpty,
        );
        final controller = tester
            .widget<AnalysisPage>(find.byType(AnalysisPage))
            .controller;
        late Future<void> run;
        late int job;
        await tester.runAsync(() async {
          final estimate = await controller.estimate(book);
          job = await controller.prepare(estimate, mode: 'full');
          run = controller.start(job);
          final watch = Stopwatch()..start();
          while (calls == 0) {
            if (watch.elapsed > const Duration(seconds: 5)) {
              throw StateError('Offline request did not start');
            }
            await Future<void>.delayed(const Duration(milliseconds: 10));
          }
        });
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.inactive,
        );
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
        await tester.pump();
        expect(request.cancelled, platform == TargetPlatform.android);
        gate.complete();
        await tester.runAsync(() => run);
        await tester.pump();
        expect(
          (await tester.runAsync(() => store.analysisJob(job)))!.status,
          platform == TargetPlatform.android ? 'paused' : 'complete',
        );
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.inactive,
        );
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        await tester.pump();
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 60)),
        );
        expect(calls, 1);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
        await tester.runAsync(store.close);
      },
    );
  }
}
