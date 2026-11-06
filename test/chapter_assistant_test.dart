import 'dart:async';
import 'dart:convert';

import 'package:bandu_reader/ai/chapter_assistant.dart';
import 'package:bandu_reader/ai/chat_client.dart';
import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/key_vault.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

class _Vault implements KeyVault {
  Completer<void>? entered, release;
  @override
  Future<String?> read(String id) async {
    entered?.complete();
    if (release != null) await release!.future;
    return 'test-only';
  }

  @override
  Future<void> write(String id, String value) async {}
  @override
  Future<void> delete(String id) async {}
}

class _Request extends ChatRequest {
  _Request(this.response, this.sent);
  final String response;
  final void Function(List<Map<String, String>>) sent;
  @override
  Stream<ChatEvent> stream(
    ApiProfile profile,
    String key,
    List<Map<String, String>> messages, {
    Uri? testEndpoint,
  }) async* {
    sent(messages);
    expect(profile.maxTokens, lessThanOrEqualTo(1024));
    yield ChatEvent(text: response, usage: 13, finish: 'stop');
  }
}

void main() {
  late ReaderStore store;
  late AiRepository repo;
  late int book;
  setUp(() async {
    store = ReaderStore.forTest(NativeDatabase.memory());
    repo = AiRepository(store);
    book = await store.addBook('书', 'source.txt');
    await repo.saveProfile(
      const ApiProfile(
        id: 'test',
        name: '模拟接口',
        baseUrl: 'https://example.com',
        model: 'test',
        isDefault: true,
      ),
    );
  });
  tearDown(() => store.close());
  test('helper sends only explicit samples, parses streamed JSON and records usage without applying a directory', () async {
    List<Map<String, String>>? sent;
    int? usage;
    final assistant = ChapterPatternAssistant(
      repo,
      _Vault(),
      requestFactory: () =>
          _Request(jsonEncode({'pattern': r'^第[一二三]+章.*$'}), (m) => sent = m),
    );
    final result = await assistant.suggest(
      book,
      ['第一章 石桥', '第二章 林间'],
      permitted: () => true,
      onUsage: (u) async => usage = u,
    );
    expect(result, r'^第[一二三]+章.*$');
    expect(usage, 13);
    expect(
      sent!.last['content'],
      jsonEncode({
        '标题示例': ['第一章 石桥', '第二章 林间'],
      }),
    );
    expect(await store.chapters(book), isEmpty);
  });
  test(
    'background or cancellation during key retrieval prevents network request',
    () async {
      final vault = _Vault()
        ..entered = Completer<void>()
        ..release = Completer<void>();
      var calls = 0, permitted = true;
      final assistant = ChapterPatternAssistant(
        repo,
        vault,
        requestFactory: () => _Request('{}', (_) => calls++),
      );
      final pending = assistant.suggest(book, [
        '第一章',
        '第二章',
      ], permitted: () => permitted);
      final assertion = expectLater(pending, throwsStateError);
      await vault.entered!.future;
      permitted = false;
      assistant.cancel();
      vault.release!.complete();
      await assertion;
      expect(calls, 0);
    },
  );
  for (final response in [
    '{"pattern":42}',
    'not-json',
    jsonEncode({'pattern': 'a' * 513}),
  ]) {
    test('helper rejects malformed pattern response $response', () async {
      final assistant = ChapterPatternAssistant(
        repo,
        _Vault(),
        requestFactory: () => _Request(response, (_) {}),
      );
      await expectLater(
        assistant.suggest(book, ['第一章', '第二章'], permitted: () => true),
        throwsFormatException,
      );
      expect(await store.chapters(book), isEmpty);
    });
  }
}
