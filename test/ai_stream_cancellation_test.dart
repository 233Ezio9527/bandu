import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/ai/chat_client.dart';
import 'package:bandu_reader/ai/models.dart';
import 'package:flutter_test/flutter_test.dart';

ApiProfile _profile({int retries = 2}) => ApiProfile(
  id: 'synthetic',
  name: 'Synthetic loopback',
  baseUrl: 'https://example.invalid/v1',
  model: 'synthetic',
  timeoutSeconds: 10,
  retries: retries,
  maxTokens: 64,
);

String _sse(String text, {String? finish}) =>
    'data: ${jsonEncode({
      'choices': [
        {
          'delta': {'content': text},
          'finish_reason': finish,
        },
      ],
    })}\n\n';

void _metadata(IOSink response, int count) {
  for (var i = 1; i <= count; i++) {
    final value = i.isOdd
        ? {
            'choices': [],
            'usage': {'total_tokens': i},
          }
        : {
            'choices': [
              {'delta': <String, Object?>{}},
            ],
          };
    response.write('data: ${jsonEncode(value)}\n\n');
  }
}

Future<void> _eventLoopTurn() {
  final reached = Completer<void>();
  Timer.run(reached.complete);
  return reached.future;
}

class _Server {
  _Server(this.server);
  final HttpServer server;
  late final StreamSubscription<HttpRequest> subscription;
  final release = Completer<void>();
  final handlers = <Future<void>>[];
  final sockets = <Socket>[];
  final unexpectedErrors = <Object>[];
  int calls = 0;

  Uri get endpoint =>
      Uri.parse('http://127.0.0.1:${server.port}/v1/chat/completions');

  static Future<_Server> start(
    Future<void> Function(HttpRequest, _Server) handle,
  ) async {
    final fixture = _Server(
      await HttpServer.bind(InternetAddress.loopbackIPv4, 0),
    );
    fixture.subscription = fixture.server.listen(
      (incoming) {
        final work = () async {
          fixture.calls++;
          try {
            await incoming.drain<void>();
            final response = incoming.response;
            response.bufferOutput = false;
            response.headers.contentType = ContentType(
              'text',
              'event-stream',
              charset: 'utf-8',
            );
            unawaited(
              response.done.then<void>(
                (_) {},
                onError: (Object error) {
                  if (error is! HttpException && error is! SocketException) {
                    fixture.unexpectedErrors.add(error);
                  }
                },
              ),
            );
            await handle(incoming, fixture);
          } on HttpException {
            // A cancelled or timed-out client deliberately closes the peer.
          } on SocketException {
            // A cancelled or timed-out client deliberately closes the peer.
          } catch (error) {
            fixture.unexpectedErrors.add(error);
          }
        }();
        fixture.handlers.add(work);
        unawaited(work);
      },
      onError: (Object error) {
        fixture.unexpectedErrors.add(error);
      },
    );
    return fixture;
  }

  Future<void> close() async {
    if (!release.isCompleted) release.complete();
    for (final socket in sockets) {
      socket.destroy();
    }
    await server.close(force: true).timeout(const Duration(seconds: 2));
    await subscription.cancel().timeout(const Duration(seconds: 2));
    await Future.wait(handlers).timeout(const Duration(seconds: 2));
    expect(unexpectedErrors, isEmpty);
  }
}

Stream<ChatEvent> _events(
  ChatRequest request,
  _Server fixture, {
  int retries = 2,
}) => request.stream(
  _profile(retries: retries),
  'synthetic-only-key',
  const [],
  testEndpoint: fixture.endpoint,
);

void main() {
  test('many metadata-only events still allow a normal completed response', () async {
    final fixture = await _Server.start((incoming, _) async {
      _metadata(incoming.response, 512);
      incoming.response.write(
        '${_sse('normal after metadata')}${_sse('', finish: 'stop')}data: [DONE]\n\n',
      );
      await incoming.response.close();
    });
    final request = ChatRequest();
    try {
      final events = await _events(request, fixture).toList();
      expect(events.map((e) => e.text).join(), 'normal after metadata');
      expect(events.where((e) => e.usage != null), hasLength(256));
      expect(events.last.finish, 'stop');
      expect(events.last.attempt, 1);
      expect(fixture.calls, 1);
    } finally {
      request.cancel();
      await fixture.close();
    }
  });

  test(
    'cancel a pending read after many metadata events without retry',
    () async {
      final fixture = await _Server.start((incoming, server) async {
        _metadata(incoming.response, 512);
        await incoming.response.flush();
        await server.release.future;
        await incoming.response.close();
      });
      final request = ChatRequest();
      final received = Completer<void>();
      var initial = true, count = 0, text = '';
      final reading = () async {
        await for (final event in _events(request, fixture)) {
          text += event.text;
          if (initial) {
            initial = false;
          } else if (++count == 512) {
            received.complete();
          }
        }
      }();
      final checked = expectLater(reading, completes);
      try {
        await received.future.timeout(const Duration(seconds: 5));
        await _eventLoopTurn();
        request.cancel();
        await checked.timeout(const Duration(seconds: 2));
        expect(count, 512);
        expect(text, isEmpty);
        expect(fixture.calls, 1);
      } finally {
        request.cancel();
        await fixture.close();
      }
    },
  );

  test(
    'late real connection abort after cancel produces no uncaught error',
    () async {
      final detached = Completer<Socket>();
      final fixture = await _Server.start((incoming, server) async {
        final socket = await incoming.response.detachSocket(
          writeHeaders: false,
        );
        server.sockets.add(socket);
        socket.write(
          'HTTP/1.1 200 OK\r\n'
          'Content-Type: text/event-stream; charset=utf-8\r\n'
          'Connection: close\r\n\r\n',
        );
        _metadata(socket, 32);
        await socket.flush();
        detached.complete(socket);
        await server.release.future;
      });
      final request = ChatRequest();
      final received = Completer<void>();
      final complete = Completer<void>();
      final uncaught = <Object>[];
      var initial = true, count = 0;
      runZonedGuarded(() {
        () async {
          await for (final event in _events(request, fixture)) {
            expect(event.text, isEmpty);
            if (initial) {
              initial = false;
            } else if (++count == 32) {
              received.complete();
            }
          }
        }().then<void>(
          (_) => complete.complete(),
          onError: (Object error, StackTrace stack) =>
              complete.completeError(error, stack),
        );
      }, (error, stack) => uncaught.add(error));
      final checked = expectLater(complete.future, completes);
      try {
        final socket = await detached.future.timeout(
          const Duration(seconds: 5),
        );
        await received.future.timeout(const Duration(seconds: 5));
        await _eventLoopTurn();
        request.cancel();
        socket.destroy();
        await checked.timeout(const Duration(seconds: 2));
        await _eventLoopTurn();
        expect(uncaught, isEmpty);
        expect(fixture.calls, 1);
      } finally {
        request.cancel();
        await fixture.close();
      }
    },
  );

  test(
    'idle SSE timeout before text remains retryable with retries disabled',
    () async {
      final fixture = await _Server.start((incoming, server) async {
        _metadata(incoming.response, 32);
        await incoming.response.flush();
        await server.release.future;
        await incoming.response.close();
      });
      final request = ChatRequest();
      try {
        await expectLater(
          _events(request, fixture, retries: 0).drain<void>(),
          throwsA(
            isA<ChatFailure>().having((e) => e.retryable, 'retryable', isTrue),
          ),
        );
        expect(request.cancelled, isFalse);
        expect(fixture.calls, 1);
      } finally {
        request.cancel();
        await fixture.close();
      }
    },
  );

  test(
    'idle SSE timeout after partial text never automatically retries',
    () async {
      final fixture = await _Server.start((incoming, server) async {
        _metadata(incoming.response, 32);
        incoming.response.write(_sse('keep this partial output'));
        await incoming.response.flush();
        await server.release.future;
        await incoming.response.close();
      });
      final request = ChatRequest();
      var text = '';
      try {
        await expectLater(() async {
          await for (final event in _events(request, fixture)) {
            text += event.text;
          }
        }(), throwsA(isA<ChatFailure>()));
        expect(text, 'keep this partial output');
        expect(fixture.calls, 1);
      } finally {
        request.cancel();
        await fixture.close();
      }
    },
  );
}
