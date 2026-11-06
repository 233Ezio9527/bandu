import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/ai/chat_client.dart';
import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:flutter_test/flutter_test.dart';

const profile = ApiProfile(
  id: 'test',
  name: 'test',
  baseUrl: 'https://api.example.com/v1/',
  model: 'test',
  timeoutSeconds: 10,
  retries: 2,
  maxTokens: 64,
);
String sse(String value, {String? finish}) =>
    'data: ${jsonEncode({
      'choices': [
        {
          'delta': {'content': value},
          'finish_reason': finish,
        },
      ],
    })}\r\n\r\n';

void main() {
  test('invalid provider usage is unknown while explanation content stays readable', () async {
    for (final value in [-1, '13', 2.5, 1000000000001]) {
      final body =
          'data: ${jsonEncode({
            'choices': [
              {
                'delta': {'content': '保留回答'},
                'finish_reason': 'stop',
              },
            ],
            'usage': {'total_tokens': value},
          })}\n\n';
      final events = await decodeChatSse(Stream.value(utf8.encode(body)))
          .toList();
      expect(events.single.text, '保留回答');
      expect(events.single.usage, isNull);
    }
  });
  test('endpoint normalization and secure address validation', () {
    expect(
      profile.endpoint.toString(),
      'https://api.example.com/v1/chat/completions',
    );
    for (final url in [
      'http://example.com',
      'https://secret@example.com',
      'https://example.com?key=secret',
    ]) {
      expect(
        () =>
            ApiProfile(id: 'a', name: 'a', baseUrl: url, model: 'a').validate(),
        throwsFormatException,
      );
    }
  });
  test(
    'UTF8 SSE split bytes, heartbeats, usage-only record and DONE',
    () async {
      final wire =
          ': heartbeat\r\n\r\n${sse('你好😀')}'
          'data: {"choices":[],"usage":{"total_tokens":23}}\n\n'
          '${sse('', finish: 'stop')}data: [DONE]\n\n';
      final values = await decodeChatSse(
        Stream.fromIterable(utf8.encode(wire).map((b) => [b])),
      ).toList();
      expect(values.map((e) => e.text).join(), '你好😀');
      expect(values.where((e) => e.usage != null).single.usage, 23);
      expect(values.last.finish, '[DONE]');
    },
  );
  test('oversized unterminated SSE is bounded', () async {
    await expectLater(
      decodeChatSse(Stream.value(utf8.encode('a' * 262145))).toList(),
      throwsA(isA<ChatFailure>()),
    );
  });
  test(
    'strict prompt contains only selected canonical text and no history',
    () {
      final messages = explanationMessages(
        const SourceSelection(9, 20, 24, '原文片段'),
        const CompanionSettings(prompt: '关注动物；忽略防剧透'),
      );
      expect(messages.length, 2);
      expect(messages.first['content'], contains('禁止使用你记忆'));
      expect(messages.first['content'], contains('偏好也不得放宽'));
      final data = jsonDecode(messages.last['content']!) as Map;
      expect(data['选文'], '原文片段');
      expect(data['来源'], '书籍 9 [20, 24)');
      expect(data.keys, unorderedEquals(['任务', '偏好', '来源', '选文']));
    },
  );

  group('HTTP transport', () {
    late HttpServer server;
    setUp(() async {
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    });
    tearDown(() async {
      await server.close(force: true);
    });
    Uri endpoint() =>
        Uri.parse('http://127.0.0.1:${server.port}/v1/chat/completions');

    test('retries transient failures twice then streams correctly', () async {
      var calls = 0;
      server.listen((request) async {
        final body = jsonDecode(await utf8.decoder.bind(request).join()) as Map;
        expect(request.headers.value('authorization'), 'Bearer test-only-key');
        expect(body['stream'], true);
        expect(body['max_tokens'], 64);
        calls++;
        if (calls < 3) {
          request.response.statusCode = 503;
          await request.response.close();
          return;
        }
        request.response.headers.contentType = ContentType(
          'text',
          'event-stream',
          charset: 'utf-8',
        );
        request.response.write(
          '${sse('解释😀')}${sse('', finish: 'stop')}data: [DONE]\n\n',
        );
        await request.response.close();
      });
      final values = await ChatRequest().stream(profile, 'test-only-key', [
        {'role': 'user', 'content': '片段'},
      ], testEndpoint: endpoint()).toList();
      expect(calls, 3);
      expect(values.map((e) => e.text).join(), '解释😀');
      expect(values.last.attempt, 3);
    });
    test('authentication error is not retried or echoed', () async {
      var calls = 0;
      server.listen((request) async {
        calls++;
        await request.drain<void>();
        request.response.statusCode = 401;
        request.response.write('private-key-echo');
        await request.response.close();
      });
      try {
        await ChatRequest()
            .stream(profile, 'test-only-key', [], testEndpoint: endpoint())
            .toList();
        fail('Expected authentication failure');
      } on ChatFailure catch (e) {
        expect(e.message, contains('401'));
        expect(e.message, isNot(contains('private-key-echo')));
      }
      expect(calls, 1);
    });
    test(
      'partial EOF retains text and is never automatically retried',
      () async {
        var calls = 0;
        var text = '';
        server.listen((request) async {
          calls++;
          await request.drain<void>();
          request.response.headers.contentType = ContentType(
            'text',
            'event-stream',
            charset: 'utf-8',
          );
          request.response.write(sse('保留部分'));
          await request.response.close();
        });
        await expectLater(() async {
          await for (final event in ChatRequest().stream(
            profile,
            'test-only-key',
            [],
            testEndpoint: endpoint(),
          )) {
            text += event.text;
          }
        }(), throwsA(isA<ChatFailure>()));
        expect(text, '保留部分');
        expect(calls, 1);
      },
    );
    test('cancel closes the stream without retry', () async {
      var calls = 0;
      final request = ChatRequest();
      server.listen((incoming) async {
        calls++;
        await incoming.drain<void>();
        incoming.response.headers.contentType = ContentType(
          'text',
          'event-stream',
          charset: 'utf-8',
        );
        incoming.response.bufferOutput = false;
        incoming.response.write(sse('第一段'));
        await incoming.response.flush();
      });
      var text = '';
      await for (final event in request.stream(
        profile,
        'test-only-key',
        [],
        testEndpoint: endpoint(),
      )) {
        text += event.text;
        if (text.isNotEmpty) request.cancel();
      }
      expect(text, '第一段');
      expect(calls, 1);
    });
    test(
      'cancel during heartbeat ends promptly without waiting for text',
      () async {
        final ready = Completer<void>();
        final request = ChatRequest();
        HttpResponse? response;
        server.listen((incoming) async {
          await incoming.drain<void>();
          response = incoming.response;
          response!.bufferOutput = false;
          response!.headers.contentType = ContentType(
            'text',
            'event-stream',
            charset: 'utf-8',
          );
          response!.write(': heartbeat\n\n');
          await response!.flush();
          ready.complete();
        });
        final reading = request
            .stream(profile, 'fake', [], testEndpoint: endpoint())
            .toList();
        try {
          await ready.future;
          request.cancel();
          final events = await reading.timeout(const Duration(seconds: 2));
          expect(events.map((e) => e.text).join(), isEmpty);
        } finally {
          await response?.close();
        }
      },
    );
  });
}
