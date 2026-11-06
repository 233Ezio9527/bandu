import 'dart:async';

import 'package:bandu_reader/ai/chat_client.dart';
import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/task_routes.dart';
import 'package:bandu_reader/ai/usage_tracked_request.dart';
import 'package:bandu_reader/ai/work_coordinator.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

class _Request extends ChatRequest {
  bool sent = false;
  @override
  Stream<ChatEvent> stream(
    ApiProfile profile,
    String key,
    List<Map<String, String>> messages, {
    Uri? testEndpoint,
  }) async* {
    sent = true;
    yield const ChatEvent(text: '完成', usage: 2, finish: '[DONE]');
  }
}

void main() {
  test('queued interactive question runs after active request and ahead of next background packet', () async {
    final coordinator = AiWorkCoordinator(), order = <String>[];
    final active = await coordinator.acquire(background: true);
    final background = coordinator.acquire(background: true).then((lease) {
      order.add('background');
      return lease;
    });
    final interactive = coordinator.acquire().then((lease) {
      order.add('interactive');
      return lease;
    });
    await Future<void>.delayed(Duration.zero);
    expect(order, isEmpty);
    expect(coordinator.backgroundActive, true);
    active.release();
    final foreground = await interactive;
    expect(order, ['interactive']);
    expect(coordinator.backgroundActive, false);
    expect(coordinator.waitingBackground, 1);
    foreground.release();
    final last = await background;
    foreground.release();
    expect(order, ['interactive', 'background']);
    expect(coordinator.backgroundActive, true);
    last.release();
    expect(coordinator.backgroundActive, false);
  });
  test('cancelled queue entry and already completed cancellation do not steal a slot', () async {
    final coordinator = AiWorkCoordinator(), cancel = Completer<void>();
    final active = await coordinator.acquire(background: true);
    final assertion = expectLater(
      coordinator.acquire(cancelled: cancel.future),
      throwsA(isA<AiWorkCancelled>()),
    );
    cancel.complete();
    await assertion;
    expect(coordinator.waitingInteractive, 0);
    active.release();
    final already = Completer<void>()..complete();
    await expectLater(
      coordinator.acquire(cancelled: already.future),
      throwsA(isA<AiWorkCancelled>()),
    );
    final lease = await coordinator.acquire();
    lease.release();
  });
  test(
    'waiting cancellation makes no usage record and does not invoke transport',
    () async {
      final coordinator = AiWorkCoordinator(),
          store = ReaderStore.forTest(NativeDatabase.memory());
      final active = await coordinator.acquire(background: true),
          inner = _Request();
      try {
        final book = await store.addBook('排队', '/synthetic.txt');
        final request = UsageTrackedRequest(
          inner,
          store: store,
          bookId: book,
          task: AiTask.explanation,
          coordinator: coordinator,
        );
        final future = request.stream(
          const ApiProfile(
            id: 'test',
            name: '测试',
            baseUrl: 'https://example.invalid/v1',
            model: 'synthetic',
          ),
          'local',
          const [
            {'role': 'user', 'content': 'x'},
          ],
        ).drain<void>();
        final assertion = expectLater(future, throwsA(isA<AiWorkCancelled>()));
        await Future<void>.delayed(Duration.zero);
        expect(coordinator.waitingInteractive, 1);
        expect((await store.usageTotals()).attempts, 0);
        request.cancel();
        await assertion;
        expect(inner.sent, false);
        expect((await store.usageTotals()).attempts, 0);
      } finally {
        active.release();
        await store.close();
      }
    },
  );
  test(
    'rejected preflight releases transport slot without a local attempt',
    () async {
      final coordinator = AiWorkCoordinator(),
          store = ReaderStore.forTest(NativeDatabase.memory()),
          inner = _Request();
      try {
        final book = await store.addBook('边界', '/synthetic.txt');
        final request =
            UsageTrackedRequest(
                inner,
                store: store,
                bookId: book,
                task: AiTask.explanation,
                coordinator: coordinator,
              )
              ..beforeDispatch = () async {
                throw StateError('范围变化');
              };
        await expectLater(
          request.stream(
            const ApiProfile(
              id: 'test',
              name: '测试',
              baseUrl: 'https://example.invalid/v1',
              model: 'synthetic',
            ),
            'local',
            const [
              {'role': 'user', 'content': 'x'},
            ],
          ).drain<void>(),
          throwsStateError,
        );
        expect(inner.sent, false);
        expect(await store.usageAttempts(), isEmpty);
        final next = await coordinator
            .acquire(background: true)
            .timeout(const Duration(seconds: 2));
        next.release();
      } finally {
        await store.close();
      }
    },
  );
}
