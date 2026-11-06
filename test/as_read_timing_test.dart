import 'dart:async';
import 'dart:convert';

import 'package:bandu_reader/ai/chat_client.dart';
import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/ai/work_coordinator.dart';
import 'package:bandu_reader/analysis/controller.dart';
import 'package:bandu_reader/analysis/as_read_planner.dart';
import 'package:bandu_reader/core/epub_source.dart';
import 'package:bandu_reader/core/read_scope.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

import 'ai_repository_test.dart' show MemoryVault;
import 'helpers/real_ui_wait.dart';

class _Answer extends ChatRequest {
  _Answer(this.run, this.fail);
  final Future<void> Function(List<Map<String, String>>) run;
  final bool Function() fail;
  @override
  Stream<ChatEvent> stream(
    ApiProfile profile,
    String key,
    List<Map<String, String>> messages, {
    Uri? testEndpoint,
  }) async* {
    await Future.any([run(messages), whenCancelled]);
    if (cancelled) return;
    yield ChatEvent(
      text: fail()
          ? 'invalid-json'
          : jsonEncode({'summary': '本地模拟解析。', 'facts': []}),
      usage: 10,
      finish: 'stop',
    );
  }
}

class _Fixture {
  final store = ReaderStore.forTest(NativeDatabase.memory());
  final coordinator = AiWorkCoordinator();
  late AnalysisController controller;
  late int book, job;
  int calls = 0;
  int? failAt;
  final sent = <String>[];
  Future<void>? holdFirst;

  AnalysisReadingView view({
    int position = 3000,
    bool active = true,
    bool idle = true,
  }) => AnalysisReadingView(
    bookId: book,
    position: position,
    visible: const [],
    active: active,
    idle: idle,
  );

  Future<void> init() async {
    final ai = AiRepository(store), vault = MemoryVault();
    await vault.write('p', 'offline-only');
    await ai.saveProfile(
      const ApiProfile(
        id: 'p',
        name: '本地',
        baseUrl: 'https://example.invalid',
        model: 'mock',
        retries: 0,
        isDefault: true,
      ),
    );
    book = await store.addBook('计时测试', '/synthetic.txt');
    final text = '文' * 6000, assembler = BlockAssembler();
    await store.addBlocks(book, [
      ...assembler.add(text),
      ...assembler.finish(),
    ]);
    await store.addChapters(book, [ChapterEntry('长章', '', 0, text.length)]);
    await store.setState(book, 'ready');
    controller = AnalysisController(
      ai,
      vault,
      coordinator: coordinator,
      requestFactory: () => _Answer((messages) async {
        calls++;
        sent.add(jsonDecode(messages.last['content']!)['原文'] as String);
        if (calls == 1 && holdFirst != null) await holdFirst;
      }, () => calls == failAt),
    );
    job = await controller.prepare(
      await controller.estimate(book),
      mode: 'asRead',
    );
    await controller.start(job);
  }

  Future<void> close(WidgetTester tester) async {
    controller.pause(immediately: true);
    await tester.runAsync(controller.waitForIdle);
    controller.dispose();
    await tester.runAsync(store.close);
  }

  Future<void> mark(WidgetTester tester, int end) async {
    await tester.runAsync(() => store.markRead(book, [SourceRange(0, end)]));
    await controller.readChanged(book, [SourceRange(0, end)]);
  }
}

void main() {
  testWidgets('manual failed retry does not require 3000 new read units', (
    tester,
  ) async {
    final f = _Fixture()..failAt = 2;
    await tester.runAsync(f.init);
    try {
      await f.mark(tester, 5000);
      f.controller.readingChanged(f.view(position: 5000));
      await tester.pump(const Duration(seconds: 10));
      await waitForRealUi(tester, () => f.calls == 2 && !f.controller.busy);
      await tester.runAsync(f.controller.waitForIdle);
      expect(
        (await tester.runAsync(() => f.store.analysisProgress(f.job)))!.failed,
        1,
      );
      await tester.runAsync(() => f.controller.start(f.job, retryFailed: true));
      await tester.pump(const Duration(seconds: 9));
      expect(f.calls, 2);
      await tester.pump(const Duration(seconds: 1));
      await waitForRealUi(tester, () => f.calls == 3);
      await tester.runAsync(f.controller.waitForIdle);
      final progress = (await tester.runAsync(
        () => f.store.analysisProgress(f.job),
      ))!;
      expect(progress.complete, 2);
      expect(progress.failed, 0);
      expect(f.sent.last, f.sent[1]);
      final versions = await tester.runAsync(
        () => f.store
            .customSelect('SELECT status FROM analysis_outputs ORDER BY id')
            .get(),
      );
      expect(versions!.map((row) => row.read<String>('status')), [
        'complete',
        'failed',
        'complete',
      ]);
    } finally {
      await f.close(tester);
    }
  });
  testWidgets(
    'production delay does not send at read dwell and scrolling resets all ten seconds',
    (tester) async {
      final f = _Fixture();
      await tester.runAsync(f.init);
      try {
        f.controller.readingChanged(f.view());
        await tester.pump(const Duration(seconds: 2));
        await f.mark(tester, 3000);
        await tester.pump(const Duration(seconds: 7));
        expect(f.calls, 0);
        f.controller.readingChanged(f.view(idle: false));
        await tester.pump(const Duration(seconds: 15));
        expect(f.calls, 0);
        f.controller.readingChanged(f.view());
        await tester.pump(const Duration(seconds: 9));
        expect(f.calls, 0);
        await tester.pump(const Duration(seconds: 1));
        await waitForRealUi(tester, () => f.calls == 1);
        await tester.runAsync(f.controller.waitForIdle);
        expect(f.sent.single.length, 2048);
        expect(
          (await tester.runAsync(() => f.store.analysisProgress(f.job)))!
              .complete,
          1,
        );
      } finally {
        await f.close(tester);
      }
    },
  );

  testWidgets(
    'manual pause cannot be undone by new read marks or returning to foreground',
    (tester) async {
      final f = _Fixture();
      await tester.runAsync(f.init);
      try {
        await f.mark(tester, 3000);
        f.controller.readingChanged(f.view());
        await tester.pump(const Duration(seconds: 9));
        f.controller.pause();
        await tester.runAsync(f.controller.waitForIdle);
        f.controller.readingChanged(f.view(active: false));
        await tester.pump(const Duration(seconds: 30));
        f.controller.readingChanged(f.view());
        await f.mark(tester, 6000);
        await tester.pump(const Duration(seconds: 30));
        expect(f.calls, 0);
        expect(
          (await tester.runAsync(() => f.store.analysisJob(f.job)))!.status,
          'paused',
        );
      } finally {
        await f.close(tester);
      }
    },
  );

  testWidgets(
    'queued background work rechecks a tightened current read range before any API attempt',
    (tester) async {
      final f = _Fixture();
      await tester.runAsync(f.init);
      final lease = await f.coordinator.acquire();
      try {
        await f.mark(tester, 3000);
        f.controller.readingChanged(f.view());
        await tester.pump(const Duration(seconds: 10));
        await waitForRealUi(tester, () => f.coordinator.waitingBackground == 1);
        f.controller.readingChanged(f.view(position: 0));
        lease.release();
        await waitForRealUi(tester, () => !f.controller.busy);
        await tester.runAsync(f.controller.waitForIdle);
        expect(f.calls, 0);
        expect(
          (await tester.runAsync(() => f.store.usageTotals()))!.attempts,
          0,
        );
      } finally {
        lease.release();
        await f.close(tester);
      }
    },
  );

  testWidgets(
    'read marks arriving during a batch wait for a new idle admission',
    (tester) async {
      final f = _Fixture(), release = Completer<void>();
      f.holdFirst = release.future;
      await tester.runAsync(f.init);
      try {
        await f.mark(tester, 3000);
        f.controller.readingChanged(f.view());
        await tester.pump(const Duration(seconds: 10));
        await waitForRealUi(tester, () => f.calls == 1);
        await f.mark(tester, 6000);
        f.controller.readingChanged(f.view(position: 6000));
        release.complete();
        await tester.runAsync(f.controller.waitForIdle);
        expect(f.calls, 1);
        await tester.pump(const Duration(seconds: 1));
        expect(f.calls, 1);
        await tester.pump(const Duration(seconds: 10));
        await waitForRealUi(tester, () => f.calls == 3);
        await tester.runAsync(f.controller.waitForIdle);
        expect(
          (await tester.runAsync(() => f.store.analysisProgress(f.job)))!
              .complete,
          3,
        );
      } finally {
        if (!release.isCompleted) release.complete();
        await f.close(tester);
      }
    },
  );
}
