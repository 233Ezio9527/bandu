import 'dart:async';
import 'dart:convert';

import 'package:bandu_reader/ai/chat_client.dart';
import 'package:bandu_reader/ai/key_vault.dart';
import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/ai/work_coordinator.dart';
import 'package:bandu_reader/analysis/as_read_planner.dart';
import 'package:bandu_reader/analysis/controller.dart';
import 'package:bandu_reader/analysis/job_progress.dart';
import 'package:bandu_reader/core/epub_source.dart';
import 'package:bandu_reader/core/read_scope.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/ui/analysis_page.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'helpers/real_ui_wait.dart';
import 'helpers/reveal_control.dart';
import 'reading_workflow_test.dart' show closeTestStore;

Future<T> _bothClocks<T>(WidgetTester tester, Future<T> future) async {
  var done = false;
  future.then<void>(
    (_) => done = true,
    onError: (Object _, StackTrace _) {
      done = true;
    },
  );
  await waitForRealUi(
    tester,
    () => done,
    reason: 'Pending controller/database work must complete while widget and real clocks are pumped',
  );
  return future;
}

class _Vault implements KeyVault {
  @override
  Future<String?> read(String id) async => 'offline-progress-key';
  @override
  Future<void> write(String id, String value) async {}
  @override
  Future<void> delete(String id) async {}
}

class _Request extends ChatRequest {
  _Request(this.run);
  final Stream<ChatEvent> Function() run;
  @override
  Stream<ChatEvent> stream(
    ApiProfile profile,
    String key,
    List<Map<String, String>> messages, {
    Uri? testEndpoint,
  }) async* {
    // The controller may be advancing while _bothClocks pumps a frame. Keep
    // this asynchronous transport-callback assertion synchronous to that frame.
    expectSync(beforeDispatch, isNotNull);
    await beforeDispatch!();
    if (cancelled) return;
    await for (final event in run()) {
      if (cancelled) return;
      yield event;
    }
  }
}

class _Fixture {
  _Fixture(this.store, this.book, this.respond) {
    controller = _controller();
  }
  final ReaderStore store;
  final int book;
  final Stream<ChatEvent> Function(int ordinal) respond;
  late AnalysisController controller;
  int calls = 0;
  Completer<void>? release;

  AnalysisController _controller() => AnalysisController(
    AiRepository(store),
    _Vault(),
    coordinator: AiWorkCoordinator(),
    asReadDelay: Duration.zero,
    requestFactory: () => _Request(() => respond(++calls)),
  );

  Future<int> prepare(String mode) async =>
      controller.prepare(await controller.estimate(book), mode: mode);

  Future<void> mount(WidgetTester tester) => tester.pumpWidget(
    MaterialApp(
      home: AnalysisPage(
        controller: controller,
        bookId: book,
        onResults: (_) {},
      ),
    ),
  );

  Future<void> reopen(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    controller.dispose();
    controller = _controller();
    await mount(tester);
  }

  Future<void> close(WidgetTester tester) async {
    if (release case final gate? when !gate.isCompleted) gate.complete();
    controller.pause(immediately: true);
    await _bothClocks(tester, controller.waitForIdle());
    await tester.pumpWidget(const SizedBox.shrink());
    controller.dispose();
    await closeTestStore(tester, store);
  }
}

Future<_Fixture> _fixture(
  WidgetTester tester,
  List<String> chapters,
  Stream<ChatEvent> Function(int ordinal) respond,
) async {
  await tester.binding.setSurfaceSize(const Size(1280, 900));
  addTearDown(() => tester.binding.setSurfaceSize(null));
  final store = ReaderStore.forTest(NativeDatabase.memory());
  final book = await store.addBook('任务用量进度', '/synthetic-progress.txt');
  final body = chapters.join();
  await store.addBlocks(book, [TextBlock(0, 0, body)]);
  var offset = 0;
  await store.addChapters(book, [
    for (var i = 0; i < chapters.length; i++)
      ChapterEntry('第${i + 1}章', '', offset, offset += chapters[i].length),
  ]);
  await store.setState(book, 'ready');
  await AiRepository(store).saveProfile(
    const ApiProfile(
      id: 'progress',
      name: '离线进度',
      baseUrl: 'https://example.invalid',
      model: 'synthetic',
      isDefault: true,
      maxTokens: 128,
      retries: 0,
    ),
  );
  final value = _Fixture(store, book, respond);
  addTearDown(() => value.close(tester));
  return value;
}

ChatEvent _answer({int? usage}) => ChatEvent(
  text: jsonEncode({'summary': '原文中的合成片段。', 'facts': []}),
  finish: 'stop',
  usage: usage,
);

Finder _metric(String name, int job) =>
    find.byKey(ValueKey(('analysis-job-$name', job)));

String _text(WidgetTester tester, String name, int job) =>
    tester.widget<Text>(_metric(name, job)).data!;

Future<void> _tap(
  WidgetTester tester,
  String label, {
  double delta = 120,
  required int job,
}) async {
  final card = find.ancestor(
    of: _metric('reported', job),
    matching: find.byType(Card),
  );
  final button = find.descendant(
    of: card,
    matching: find.widgetWithText(TextButton, label),
  );
  await revealControl(tester, button, delta: delta);
  await tester.tap(button);
  await tester.pump();
}

Future<void> _ready(WidgetTester tester, int job) =>
    waitForRealUi(tester, () => _metric('reported', job).evaluate().isNotEmpty);

void main() {
  WidgetController.hitTestWarningShouldBeFatal = true;

  testWidgets(
    'running job shows scoped reported and unknown usage, partial execution, pause and reopen',
    (tester) async {
      final gate = Completer<void>();
      final fixture = await _fixture(tester, ['银狐在桥边。', '旅人读信。'], (
        ordinal,
      ) async* {
        if (ordinal == 1) {
          yield _answer(usage: 31);
        } else {
          yield const ChatEvent(text: '{');
          await gate.future;
          yield const ChatEvent(
            text: '"summary":"未完成片段","facts":[]}',
            finish: 'stop',
          );
        }
      });
      fixture.release = gate;
      final job = await _bothClocks(tester, fixture.prepare('full'));
      final unrelated = await fixture.store.beginUsageAttempt(
        bookId: fixture.book,
        callId: 'unrelated-explanation',
        attempt: 1,
        task: 'explanation',
        profileId: 'progress',
        profileName: '离线进度',
        model: 'synthetic',
        inputBytes: 20,
        messageCount: 1,
        outputLimit: 128,
      );
      await fixture.store.updateUsageAttempt(
        unrelated,
        outputBytes: 5,
        reportedTotal: 999,
        state: 'complete',
      );
      await fixture.mount(tester);
      await _ready(tester, job);
      await _tap(tester, '开始 / 继续', job: job);
      await waitForRealUi(
        tester,
        () =>
            fixture.calls == 2 &&
            _metric('unreported', job).evaluate().isNotEmpty &&
            _text(tester, 'unreported', job).contains('其中 1 次仍在生成') &&
            _text(tester, 'reported', job).contains('31 token'),
      );
      expect(_text(tester, 'chapters', job), contains('已完成章节 1 / 2'));
      expect(_text(tester, 'segments', job), contains('生成中 1 段'));
      expect(_text(tester, 'reported', job), isNot(contains('999')));
      expect(_text(tester, 'unreported', job), contains('未报告总量 1 次'));
      final progress = await _bothClocks(
        tester,
        loadAnalysisJobProgress(
          fixture.store,
          (await fixture.store.analysisJob(job))!,
        ),
      );
      expect(progress.usage.reportedTokens, 31);
      expect(progress.usage.attempts, 2);
      expect(progress.usage.pendingAttempts, 1);
      expect(progress.usage.estimatedTextMax, greaterThan(0));
      expect(progress.unfinishedRequests, 1);
      expect(_text(tester, 'remaining', job), contains('尚未完成 1 段'));
      expect(find.textContaining('已用与剩余可能重叠'), findsOneWidget);

      final pause = find.widgetWithText(OutlinedButton, '立即暂停');
      await revealControl(tester, pause, delta: -150);
      await tester.tap(pause);
      gate.complete();
      await _bothClocks(tester, fixture.controller.waitForIdle());
      await waitForRealUi(
        tester,
        () =>
            _metric('attempts', job).evaluate().isNotEmpty &&
            _text(tester, 'attempts', job).contains('取消 1'),
      );
      expect(_text(tester, 'reported', job), contains('31 token'));
      expect((await fixture.store.analysisJob(job))!.status, 'paused');
      await fixture.reopen(tester);
      await _ready(tester, job);
      expect(
        fixture.calls,
        2,
        reason: 'reopening must not resume an interrupted segment',
      );
      expect(_text(tester, 'reported', job), contains('31 token'));
      expect(_text(tester, 'attempts', job), contains('取消 1'));
      expect(_text(tester, 'remaining', job), contains('尚未完成 1 段'));
    },
  );

  testWidgets(
    'failed unknown attempt remains visible after explicit retry succeeds',
    (tester) async {
      final fixture = await _fixture(tester, ['银狐在桥边。'], (ordinal) async* {
        if (ordinal == 1) throw const ChatFailure('离线失败', retryable: false);
        yield _answer(usage: 13);
      });
      final job = await _bothClocks(tester, fixture.prepare('full'));
      await fixture.mount(tester);
      await _ready(tester, job);
      await _tap(tester, '开始 / 继续', job: job);
      await waitForRealUi(
        tester,
        () =>
            _metric('attempts', job).evaluate().isNotEmpty &&
            _text(tester, 'attempts', job).contains('失败 1'),
      );
      expect(_text(tester, 'unreported', job), contains('未报告总量 1 次'));
      expect(_text(tester, 'segments', job), contains('失败 1 段'));
      expect(_text(tester, 'remaining', job), contains('尚未完成 1 段'));
      expect(find.textContaining('各一次手动重试'), findsOneWidget);
      await _tap(tester, '重试失败分段', job: job);
      await waitForRealUi(
        tester,
        () =>
            _metric('reported', job).evaluate().isNotEmpty &&
            _text(tester, 'reported', job).contains('13 token') &&
            _text(tester, 'chapters', job).contains('已完成章节 1 / 1'),
      );
      expect(fixture.calls, 2);
      expect(_text(tester, 'attempts', job), contains('2 次尝试；失败 1'));
      expect(_text(tester, 'unreported', job), contains('未报告总量 1 次'));
      expect(_text(tester, 'remaining', job), contains('尚未完成 0 段'));
      final outputs = await fixture.store
          .customSelect('SELECT status FROM analysis_outputs ORDER BY id')
          .get();
      expect(outputs.map((row) => row.read<String>('status')), [
        'failed',
        'complete',
      ]);
    },
  );

  testWidgets(
    'reused job shows zero new usage and does not borrow its source job ledger',
    (tester) async {
      final fixture = await _fixture(tester, ['银狐在桥边。'], (_) async* {
        yield _answer(usage: 17);
      });
      final previous = await _bothClocks(tester, fixture.prepare('full'));
      await _bothClocks(tester, fixture.controller.start(previous));
      expect(
        (await fixture.store.analysisJob(previous))!.status,
        'complete',
        reason: fixture.controller.notice,
      );
      expect(fixture.calls, 1);
      final job = await _bothClocks(tester, fixture.prepare('full'));
      await fixture.mount(tester);
      await _ready(tester, job);
      await _tap(tester, '开始 / 继续', job: job);
      await waitForRealUi(
        tester,
        () =>
            _metric('segments', job).evaluate().isNotEmpty &&
            _text(tester, 'segments', job).contains('复用 1 段'),
      );
      expect(fixture.calls, 1);
      expect(_text(tester, 'reported', job), contains('0 token（0 次尝试）'));
      expect(_text(tester, 'attempts', job), contains('0 次调用、0 次尝试'));
      expect(_text(tester, 'chapters', job), contains('已完成章节 1 / 1'));
      expect(
        _text(tester, 'remaining', job),
        contains('输入约 0–0 token；输出约 0–0'),
      );
      final oldProgress = find.byKey(
        ValueKey(('analysis-job-progress-open', previous)),
      );
      await revealControl(tester, oldProgress);
      await tester.tap(oldProgress);
      await _ready(tester, previous);
      expect(_text(tester, 'reported', previous), contains('17 token（1 次尝试）'));
      expect(
        (await fixture.store.usageTotals(
          filter: AiUsageFilter(analysisJobId: job),
        )).attempts,
        0,
      );
    },
  );

  testWidgets('asRead completed fragments are displayed as a partial chapter', (
    tester,
  ) async {
    final fixture = await _fixture(tester, ['文' * 6000], (_) async* {
      yield _answer(usage: 9);
    });
    final job = await _bothClocks(tester, fixture.prepare('asRead'));
    await fixture.store.markRead(fixture.book, [const SourceRange(0, 4096)]);
    fixture.controller.readingChanged(
      AnalysisReadingView(
        bookId: fixture.book,
        position: 4096,
        visible: const [],
        active: true,
        idle: true,
      ),
    );
    await fixture.mount(tester);
    await _ready(tester, job);
    await _tap(tester, '开始 / 继续', job: job);
    await waitForRealUi(
      tester,
      () =>
          fixture.calls == 2 &&
          _metric('chapters', job).evaluate().isNotEmpty &&
          _text(
            tester,
            'chapters',
            job,
          ).contains('已完成章节 0 / 1 章；另有 1 章仅完成部分片段'),
    );
    expect(_text(tester, 'segments', job), contains('已完成 2 / 3 段'));
    expect(_text(tester, 'reported', job), contains('18 token（2 次尝试）'));
    expect(_text(tester, 'remaining', job), contains('尚未完成 1 段'));
    expect(find.textContaining('估算不扩大权限'), findsOneWidget);
    final unchangedRead = await fixture.store.readRanges(fixture.book, 0, 6000);
    expect(unchangedRead, [const SourceRange(0, 4096)]);
    expect(coversRange(unchangedRead, const SourceRange(4096, 6000)), false);
  });
}
