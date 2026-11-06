import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:bandu_reader/ai/chat_client.dart';
import 'package:bandu_reader/ai/fallback_request.dart';
import 'package:bandu_reader/ai/key_vault.dart';
import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/pricing.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/ai/task_routes.dart';
import 'package:bandu_reader/ai/usage_tracked_request.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

const _messages = [
  {'role': 'system', 'content': '只处理本地合成原文。'},
  {'role': 'user', 'content': '银狐🦊仍在桥边。'},
];

class _Vault implements KeyVault, CredentialVersionedVault {
  final values = <String, String>{'b': 'synthetic-backup-key'};
  final reads = <String>[];
  final versions = <String, int>{};
  @override
  Future<Object> credentialVersion(String id) async => versions[id] ?? 0;
  @override
  Future<String?> read(String id) async {
    reads.add(id);
    return values[id];
  }

  @override
  Future<void> write(String id, String value) async {
    values[id] = value;
    versions[id] = (versions[id] ?? 0) + 1;
  }

  @override
  Future<void> delete(String id) async {
    values.remove(id);
    versions[id] = (versions[id] ?? 0) + 1;
  }
}

class _Loopback {
  _Loopback(this.server);
  final HttpServer server;
  final requests = <Map<String, Object?>>[];
  final errors = <Object>[];
  Future<void> Function(HttpResponse, Map<String, dynamic>)? respond;
  Uri get endpoint =>
      Uri.parse('http://127.0.0.1:${server.port}/chat/completions');
  static Future<_Loopback> start() async {
    final result = _Loopback(
      await HttpServer.bind(InternetAddress.loopbackIPv4, 0),
    );
    result.server.listen((request) async {
      try {
        final body = jsonDecode(
          await utf8.decoder.bind(request).join(),
        ) as Map<String, dynamic>;
        result.requests.add({
          'body': body,
          'authorization': request.headers.value(
            HttpHeaders.authorizationHeader,
          ),
          'path': request.uri.path,
        });
        if (result.respond != null) {
          await result.respond!(request.response, body);
        } else {
          request.response.statusCode = HttpStatus.serviceUnavailable;
          await request.response.close();
        }
      } catch (error) {
        result.errors.add(error);
        await request.response.close();
      }
    });
    return result;
  }

  Future<void> close() async => server.close(force: true);
}

Future<void> _reply(HttpResponse response, {bool partial = false}) async {
  response.headers.contentType = ContentType(
    'text',
    'event-stream',
    charset: 'utf-8',
  );
  response.write(
    'data: ${jsonEncode({
      'choices': [
        {
          'delta': {'content': '保留的合成回答🦊'},
          'finish_reason': null,
        },
      ],
    })}\n\n',
  );
  if (!partial) {
    response.write(
      'data: ${jsonEncode({
        'choices': [
          {'delta': {}, 'finish_reason': 'stop'},
        ],
        'usage': {'prompt_tokens': 8, 'completion_tokens': 4, 'total_tokens': 12},
      })}\n\n',
    );
    response.write('data: [DONE]\n\n');
  }
  await response.close();
}

/// Deliberately ignores the effective retry count but still delegates every
/// socket send to the real ChatRequest. The logical guard must cap this too.
class _IgnoresRetryLimit extends ChatRequest {
  @override
  Stream<ChatEvent> stream(
    ApiProfile profile,
    String key,
    List<Map<String, String>> messages, {
    Uri? testEndpoint,
  }) async* {
    for (var attempt = 1; attempt <= 5; attempt++) {
      final child = ChatRequest()..beforeDispatch = beforeDispatch;
      try {
        await for (final event in child.stream(
          ApiProfile.fromJson({...profile.toJson(), 'retries': 0}),
          key,
          messages,
          testEndpoint: testEndpoint,
        )) {
          yield ChatEvent(
            text: event.text,
            usage: event.usage,
            finish: event.finish,
            attempt: attempt,
            tokenUsage: event.tokenUsage,
          );
        }
        return;
      } on ChatFailure catch (failure) {
        if (!failure.retryable) rethrow;
      } finally {
        child.cancel();
      }
    }
  }
}

void main() {
  late ReaderStore store;
  late AiRepository ai;
  late _Vault vault;
  late _Loopback http;
  late int book;
  var created = 0;
  const settings = CompanionSettings(profileId: 'p', fallbackProfileId: 'b');
  ApiProfile primary(int retries) => ApiProfile(
    id: 'p',
    name: '合成主接口',
    baseUrl: 'https://primary.invalid',
    model: 'primary',
    retries: retries,
    maxTokens: 128,
    pricing: const ApiPricing(
      model: 'primary',
      currency: 'CNY',
      inputMicroPerMillion: 2000000,
      outputMicroPerMillion: 3000000,
    ),
  );
  ApiProfile backup(int retries) => ApiProfile(
    id: 'b',
    name: '合成备用接口',
    baseUrl: 'https://backup.invalid',
    model: 'backup',
    retries: retries,
    maxTokens: 2048,
    pricing: const ApiPricing(
      model: 'backup',
      currency: 'USD',
      inputMicroPerMillion: 1000000,
      outputMicroPerMillion: 2000000,
    ),
  );
  Future<void> profiles(int p, int b) async {
    await ai.saveProfile(primary(p));
    await ai.saveProfile(backup(b));
  }

  FallbackChatRequest request({ChatRequest? first, String fallback = 'b'}) =>
      FallbackChatRequest(
        first ?? ChatRequest(),
        createRequest: () {
          created++;
          return ChatRequest();
        },
        repository: ai,
        vault: vault,
        bookId: book,
        configuredProfileId: fallback,
      );

  setUp(() async {
    store = ReaderStore.forTest(NativeDatabase.memory());
    ai = AiRepository(store);
    vault = _Vault();
    http = await _Loopback.start();
    created = 0;
    book = await store.addBook('纯本地HTTP合成样本', '/synthetic.txt');
    await profiles(2, 2);
    await ai.saveSettings(book, settings);
  });
  tearDown(() async {
    await http.close();
    await store.close();
    expect(http.errors, isEmpty);
  });

  for (var p = 0; p <= 2; p++) {
    for (var b = 0; b <= 2; b++) {
      test(
        'real HTTP retries share one budget: primary=$p backup=$b',
        () async {
          await profiles(p, b);
          await expectLater(
            request()
                .stream(
                  primary(p),
                  'synthetic-primary-key',
                  _messages,
                  testEndpoint: http.endpoint,
                )
                .drain<void>(),
            throwsA(isA<ChatFailure>()),
          );
          final primaryCount = math.min(p, 1) + 1;
          final backupCount = math.min(b, 2 - primaryCount) + 1;
          final bodies = http.requests
              .map((entry) => entry['body'] as Map)
              .toList();
          expect(bodies.map((body) => body['model']), [
            ...List.filled(primaryCount, 'primary'),
            ...List.filled(backupCount, 'backup'),
          ]);
          expect(http.requests.length, primaryCount + backupCount);
          expect(http.requests.length, lessThanOrEqualTo(3));
          expect(created, 1);
          for (var index = 0; index < bodies.length; index++) {
            expect(bodies[index]['messages'], _messages);
            expect(bodies[index]['max_tokens'], 128);
            expect(http.requests[index]['path'], '/chat/completions');
            expect(
              http.requests[index]['authorization'],
              index < primaryCount
                  ? 'Bearer synthetic-primary-key'
                  : 'Bearer synthetic-backup-key',
            );
          }
          final pool = await ai.profiles();
          expect(pool.firstWhere((entry) => entry.id == 'p').retries, p);
          expect(pool.firstWhere((entry) => entry.id == 'b').retries, b);
          expect(pool.firstWhere((entry) => entry.id == 'b').maxTokens, 2048);
        },
      );
    }
  }

  test('real successful fallback keeps three honest usage rows and original pricing snapshots', () async {
    http.respond = (response, body) async {
      if (body['model'] == 'primary') {
        response.statusCode = HttpStatus.serviceUnavailable;
        await response.close();
      } else {
        await _reply(response);
      }
    };
    final tracked = UsageTrackedRequest(
      request(),
      store: store,
      bookId: book,
      task: AiTask.explanation,
    );
    final events = await tracked
        .stream(
          primary(2),
          'synthetic-primary-key',
          _messages,
          testEndpoint: http.endpoint,
        )
        .toList();
    expect(http.requests.length, 3);
    expect(events.map((e) => e.attempt).toSet(), {1, 2, 3});
    expect(
      events.last.profile!.retries,
      2,
      reason: 'Configured snapshot is distinct from the capped running retries',
    );
    expect(events.last.profile!.maxTokens, 128);
    expect(events.map((e) => e.text).join(), '保留的合成回答🦊');
    final rows = await store
        .customSelect('SELECT * FROM ai_usage_attempts ORDER BY id')
        .get();
    expect(rows.map((row) => row.read<String>('profile_id')), ['p', 'p', 'b']);
    expect(rows.map((row) => row.read<String>('state')), [
      'retried',
      'retried',
      'complete',
    ]);
    expect(rows.every((row) => row.read<int>('output_limit') == 128), true);
    expect(
      jsonDecode(rows.first.read<String>('pricing_json'))['currency'],
      'CNY',
    );
    expect(
      jsonDecode(rows.last.read<String>('pricing_json'))['currency'],
      'USD',
    );
    expect(rows.last.read<int>('reported_total'), 12);
  });

  test(
    'partial real SSE response is preserved and never retried or switched',
    () async {
      http.respond = (response, _) => _reply(response, partial: true);
      final text = <String>[];
      await expectLater(
        request()
            .stream(
              primary(2),
              'synthetic-primary-key',
              _messages,
              testEndpoint: http.endpoint,
            )
            .map((e) {
              text.add(e.text);
              return e;
            })
            .drain<void>(),
        throwsA(isA<ChatFailure>()),
      );
      expect(text.join(), '保留的合成回答🦊');
      expect(http.requests.length, 1);
      expect(created, 0);
      expect(vault.reads, isEmpty);
    },
  );

  for (final status in [400, 401, 402, 403, 404, 422]) {
    test('real HTTP$status is not retried or switched', () async {
      http.respond = (response, _) async {
        response.statusCode = status;
        await response.close();
      };
      await expectLater(
        request()
            .stream(
              primary(2),
              'synthetic-primary-key',
              _messages,
              testEndpoint: http.endpoint,
            )
            .drain<void>(),
        throwsA(isA<ChatFailure>()),
      );
      expect(http.requests.length, 1);
      expect(created, 0);
      expect(vault.reads, isEmpty);
    });
  }

  test('missing backup key cannot produce another HTTP request', () async {
    vault.values.clear();
    await expectLater(
      request()
          .stream(
            primary(2),
            'synthetic-primary-key',
            _messages,
            testEndpoint: http.endpoint,
          )
          .drain<void>(),
      throwsStateError,
    );
    expect(http.requests.length, 2);
    expect(created, 0);
    expect(vault.reads, ['b']);
  });

  test(
    'late backup key mutation is refused before its real HTTP send',
    () async {
      var changed = false;
      final pending = request()
        ..beforeDispatch = () async {
          if (!changed && vault.reads.isNotEmpty) {
            changed = true;
            await vault.write('b', 'synthetic-replaced-backup-key');
          }
        };
      await expectLater(
        pending
            .stream(
              primary(2),
              'synthetic-primary-key',
              _messages,
              testEndpoint: http.endpoint,
            )
            .drain<void>(),
        throwsStateError,
      );
      expect(changed, true);
      expect(http.requests.length, 2);
      expect(created, 1);
    },
  );

  test('source guard rejection causes no real HTTP send or fallback', () async {
    final pending = request()
      ..beforeDispatch = () async {
        throw StateError('Synthetic source revoked');
      };
    await expectLater(
      pending
          .stream(
            primary(2),
            'synthetic-primary-key',
            _messages,
            testEndpoint: http.endpoint,
          )
          .drain<void>(),
      throwsStateError,
    );
    expect(http.requests, isEmpty);
    expect(created, 0);
    expect(vault.reads, isEmpty);
  });

  test('global final guard caps actual HTTP even if a transport ignores effective retries', () async {
    await expectLater(
      request(first: _IgnoresRetryLimit())
          .stream(
            primary(2),
            'synthetic-primary-key',
            _messages,
            testEndpoint: http.endpoint,
          )
          .drain<void>(),
      throwsA(
        isA<ChatFailure>().having(
          (e) => e.message,
          'task budget',
          contains('自动请求次数已达上限'),
        ),
      ),
    );
    expect(http.requests.length, 3);
    expect(created, 0);
    expect(vault.reads, isEmpty);
  });

  test('same-profile fallback retains three primary sends and never switches to itself', () async {
    await expectLater(
      request(fallback: 'p')
          .stream(
            primary(2),
            'synthetic-primary-key',
            _messages,
            testEndpoint: http.endpoint,
          )
          .drain<void>(),
      throwsA(isA<ChatFailure>()),
    );
    expect(http.requests.length, 3);
    expect(created, 0);
    expect(vault.reads, isEmpty);
  });
}
