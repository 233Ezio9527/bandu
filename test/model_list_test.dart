import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/ai/model_list.dart';
import 'package:bandu_reader/ai/models.dart';
import 'package:flutter_test/flutter_test.dart';

const _profile = ApiProfile(
  id: 'models',
  name: '本地测试',
  baseUrl: 'https://example.invalid/v1',
  model: 'manual-model',
  timeoutSeconds: 10,
);
const _secret = 'model-list-test-only-key';

void main() {
  test('models endpoint accepts a base or full completions path without changing version prefixes', () {
    for (final pair in {
      'https://example.invalid': 'https://example.invalid/models',
      'https://example.invalid/v1/': 'https://example.invalid/v1/models',
      'https://example.invalid/api/chat/completions':
          'https://example.invalid/api/models',
    }.entries) {
      expect(
        modelListEndpoint(
          ApiProfile.fromJson({..._profile.toJson(), 'baseUrl': pair.key}),
        ).toString(),
        pair.value,
      );
    }
    expect(
      () => modelListEndpoint(
        ApiProfile.fromJson({
          ..._profile.toJson(),
          'baseUrl': 'https://example.invalid?key=hidden',
        }),
      ),
      throwsFormatException,
    );
  });
  test('explicit metadata GET sends the credential header and no book body; models deduplicate and sort', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    var calls = 0;
    server.listen((request) async {
      calls++;
      expect(request.method, 'GET');
      expect(
        request.headers.value(HttpHeaders.authorizationHeader),
        'Bearer $_secret',
      );
      expect(await utf8.decoder.bind(request).join(), isEmpty);
      request.response.write(
        jsonEncode({
          'data': [
            {'id': 'z-model', 'name': '模型 Z', 'owned_by': 'provider'},
            {'id': 'a-model'},
            {'id': 'z-model', 'name': '重复'},
          ],
        }),
      );
      await request.response.close();
    });
    try {
      final models = await ModelListRequest().fetch(
        _profile,
        _secret,
        testEndpoint: Uri.parse('http://127.0.0.1:${server.port}/v1/models'),
      );
      expect(models.map((m) => m.id), ['a-model', 'z-model']);
      expect(models.last.name, '模型 Z');
      expect(models.last.owner, 'provider');
      expect(calls, 1);
      expect(_profile.model, 'manual-model');
    } finally {
      await server.close(force: true);
    }
  });
  for (final status in [302, 401, 500]) {
    test(
      'HTTP $status never exposes provider-body secrets or retries metadata lookup',
      () async {
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        var calls = 0;
        server.listen((request) async {
          calls++;
          request.response.statusCode = status;
          request.response.headers.set(
            HttpHeaders.locationHeader,
            'http://127.0.0.1:${server.port}/redirect-target',
          );
          request.response.write('$_secret provider echo');
          await request.response.close();
        });
        try {
          await expectLater(
            ModelListRequest().fetch(
              _profile,
              _secret,
              testEndpoint: Uri.parse('http://127.0.0.1:${server.port}/models'),
            ),
            throwsA(
              isA<ModelListFailure>().having(
                (e) => e.message,
                'message',
                allOf(contains('HTTP $status'), isNot(contains(_secret))),
              ),
            ),
          );
          expect(calls, 1);
        } finally {
          await server.close(force: true);
        }
      },
    );
  }
  for (final (caseIndex, value) in [
    'not-json',
    jsonEncode({
      'data': [
        {'id': 'x' * 201},
      ],
    }),
    jsonEncode({
      'data': [
        {'id': 'bad\nmodel'},
      ],
    }),
    jsonEncode({
      'data': [
        {'id': _secret},
      ],
    }),
    jsonEncode({
      'data': [
        {'id': 'safe', 'name': _secret},
      ],
    }),
    jsonEncode({
      'data': List.generate(1001, (n) => {'id': 'model-$n'}),
    }),
    'x' * (ModelListRequest.maxBytes + 1),
  ].indexed) {
    test(
      'invalid or oversized model metadata is bounded (case $caseIndex)',
      () async {
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        server.listen((request) async {
          request.response.write(value);
          try {
            await request.response.close();
          } catch (_) {}
        });
        try {
          await expectLater(
            ModelListRequest().fetch(
              _profile,
              _secret,
              testEndpoint: Uri.parse('http://127.0.0.1:${server.port}/models'),
            ),
            throwsA(
              isA<ModelListFailure>().having(
                (e) => e.message,
                'message',
                isNot(contains(_secret)),
              ),
            ),
          );
        } finally {
          await server.close(force: true);
        }
      },
    );
  }
  test(
    'cancel during a pending response resolves without a retry or late result',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0),
          started = Completer<void>(),
          release = Completer<void>();
      var calls = 0;
      server.listen((request) async {
        calls++;
        started.complete();
        await release.future;
        try {
          await request.response.close();
        } catch (_) {}
      });
      final request = ModelListRequest();
      try {
        final result = request.fetch(
          _profile,
          _secret,
          testEndpoint: Uri.parse('http://127.0.0.1:${server.port}/models'),
        );
        await started.future;
        request.cancel();
        await expectLater(
          result,
          throwsA(
            isA<ModelListFailure>().having(
              (e) => e.message,
              'message',
              contains('取消'),
            ),
          ),
        );
        expect(calls, 1);
      } finally {
        release.complete();
        await server.close(force: true);
      }
    },
  );
}
