import 'dart:async';
import 'dart:io';

import 'package:bandu_reader/ai/chat_client.dart';
import 'package:bandu_reader/ai/key_vault.dart';
import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/ai/session.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:flutter_test/flutter_test.dart';

class MemoryVault implements KeyVault {
  final values = <String, String>{};
  @override
  Future<String?> read(String id) async => values[id];
  @override
  Future<void> write(String id, String value) async {
    values[id] = value;
  }

  @override
  Future<void> delete(String id) async {
    values.remove(id);
  }
}

class FakeRequest extends ChatRequest {
  FakeRequest(this.events);
  final Stream<ChatEvent> events;
  @override
  Stream<ChatEvent> stream(
    ApiProfile profile,
    String key,
    List<Map<String, String>> messages, {
    Uri? testEndpoint,
  }) => events;
}

void main() {
  late Directory temp;
  late ReaderStore store;
  late AiRepository repository;
  late int book;
  const profile = ApiProfile(
    id: 'one',
    name: '接口一',
    baseUrl: 'https://api.deepseek.com',
    model: 'deepseek-v4-flash',
    isDefault: true,
  );
  setUp(() async {
    temp = await Directory.systemTemp.createTemp('bandu-ai-');
    store = ReaderStore(File('${temp.path}/reader.sqlite'));
    repository = AiRepository(store);
    book = await store.addBook('小说', 'test.txt');
    await store.addBlocks(book, [const TextBlock(0, 0, '第一段内容。第二段内容。')]);
  });
  tearDown(() async {
    await store.close();
    await temp.delete(recursive: true);
  });
  test(
    'default assigned per book, profile updates do not change old snapshots',
    () async {
      await repository.saveProfile(profile);
      final settings = await repository.settings(book);
      expect(settings.profileId, 'one');
      expect(settings.strict, true);
      final source = await store.selection(book, 0, 6);
      final old = await repository.create(source, profile, settings);
      await repository.save(old.update(content: '旧解释', status: 'complete'));
      const other = ApiProfile(
        id: 'two',
        name: '接口二',
        baseUrl: 'https://example.com/v1',
        model: 'other',
        isDefault: true,
      );
      await repository.saveProfile(other);
      expect(
        (await repository.profiles()).where((p) => p.isDefault).single.id,
        'two',
      );
      expect((await repository.settings(book)).profileId, 'one');
      final second = await store.addBook('新书', 'second.txt');
      expect((await repository.settings(second)).profileId, 'two');
      final newVersion = await repository.create(
        source,
        other,
        settings,
        parentId: old.id,
      );
      await repository.save(
        newVersion.update(content: '新解释', status: 'complete'),
      );
      final history = await repository.history(book);
      expect(history.length, 2);
      expect(history.first.parentId, old.id);
      expect(history.last.content, '旧解释');
      expect(history.last.profile.model, 'deepseek-v4-flash');
      await repository.deleteProfile('one');
      expect((await repository.history(book)).length, 2);
    },
  );
  test('interrupted stream recovered as paused and never resent', () async {
    final row = await repository.create(
      await store.selection(book, 0, 3),
      profile,
      const CompanionSettings(),
    );
    await repository.save(row.update(content: '已收到'));
    await repository.recoverInterrupted();
    final recovered = (await repository.history(book)).single;
    expect(recovered.status, 'paused');
    expect(recovered.content, '已收到');
    expect(recovered.error, contains('手动'));
  });
  test('source mismatch rejected before request history creation', () async {
    await expectLater(
      repository.create(
        SourceSelection(book, 0, 3, '伪造'),
        profile,
        const CompanionSettings(),
      ),
      throwsStateError,
    );
    expect(await repository.history(book), isEmpty);
  });
  test(
    'session retains failed partial version and captures source immutably',
    () async {
      await repository.saveProfile(profile);
      final vault = MemoryVault();
      await vault.write('one', 'fake');
      final events = StreamController<ChatEvent>();
      final session = CompanionSession(
        repository,
        vault,
        requestFactory: () => FakeRequest(events.stream),
      );
      final original = await store.selection(book, 0, 6);
      final generation = session.explain(
        original,
        await repository.settings(book),
      );
      events.add(const ChatEvent(text: '部分解释'));
      events.addError(const ChatFailure('网络中断'));
      await events.close();
      await generation;
      expect(session.busy, false);
      expect(session.current!.status, 'failed');
      expect(session.current!.source.text, original.text);
      expect((await repository.history(book)).single.content, '部分解释');
      session.dispose();
    },
  );
}
