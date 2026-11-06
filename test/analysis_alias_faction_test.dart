import 'dart:convert';

import 'package:bandu_reader/ai/chat_client.dart';
import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/ai/work_coordinator.dart';
import 'package:bandu_reader/analysis/controller.dart';
import 'package:bandu_reader/analysis/parsed_material.dart';
import 'package:bandu_reader/analysis/source_packets.dart';
import 'package:bandu_reader/core/material_evidence.dart';
import 'package:bandu_reader/core/epub_source.dart';
import 'package:bandu_reader/core/read_scope.dart';
import 'package:bandu_reader/core/recall.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

import 'ai_repository_test.dart' show MemoryVault;

const first = '林舟自称阿舟，加入青岚门。';
const future = '青岚门是星河会的分支。';
const alias = {
  'kind': '别名',
  'name': '阿舟',
  'text': '林舟自称阿舟。',
  'quote': '林舟自称阿舟',
  'certainty': 'explicit',
};
const faction = {
  'kind': '势力',
  'name': '青岚门',
  'text': '林舟加入青岚门。',
  'quote': '加入青岚门',
  'certainty': 'explicit',
};

class _Request extends ChatRequest {
  _Request(this.messages);
  final List<List<Map<String, String>>> messages;
  @override
  Stream<ChatEvent> stream(
    ApiProfile profile,
    String key,
    List<Map<String, String>> input, {
    Uri? testEndpoint,
  }) async* {
    await beforeDispatch?.call();
    if (cancelled) return;
    messages.add(input);
    final isFirst = input.last['content']!.contains(first);
    yield ChatEvent(
      text: jsonEncode({
        'summary': isFirst ? '林舟介绍自己并加入门派。' : '门派属于一个组织。',
        'facts': isFirst
            ? [alias, faction]
            : [
                {
                  'kind': '势力',
                  'name': '星河会',
                  'text': '青岚门属于星河会。',
                  'quote': future,
                  'certainty': 'explicit',
                },
              ],
      }),
      finish: 'stop',
    );
  }
}

void main() {
  test('alias/faction parsing preserves exact evidence and rejects fabricated aliases', () {
    const packet = AnalysisPacket(
      SourceSelection(1, 0, first.length, first),
      0,
    );
    final parsed = ParsedMaterial.parse(
      jsonEncode({
        'summary': '原文资料。',
        'facts': [alias, faction],
      }),
      packet,
    );
    expect(parsed.facts.map((f) => f.kind), ['别名', '势力']);
    final proof = MaterialEvidence.checked(1, packet.source, parsed.summary, [
      for (final f in parsed.facts) f.toJson().cast<String, String>(),
    ]);
    expect(proof.facts.first['name'], '阿舟');
    expect(
      () => ParsedMaterial.parse(
        jsonEncode({
          'summary': '原文资料。',
          'facts': [
            {...alias, 'quote': '林舟就是另一人物'},
          ],
        }),
        packet,
      ),
      throwsFormatException,
    );
  });

  test('full analysis stores searchable aliases/factions while unread later relations stay inaccessible', () async {
    final store = ReaderStore.forTest(NativeDatabase.memory());
    final ai = AiRepository(store);
    final book = await store.addBook('分阶段人物势力资料', '/synthetic.txt');
    await store.addBlocks(book, [const TextBlock(0, 0, first + future)]);
    await store.addChapters(book, [
      const ChapterEntry('一', '', 0, first.length),
      const ChapterEntry('二', '', first.length, first.length + future.length),
    ]);
    await store.setState(book, 'ready');
    await ai.saveProfile(
      const ApiProfile(
        id: 'offline',
        name: '离线',
        baseUrl: 'https://example.invalid',
        model: 'synthetic',
        isDefault: true,
      ),
    );
    final requests = <List<Map<String, String>>>[];
    final coordinator = AiWorkCoordinator();
    final controller = AnalysisController(
      ai,
      MemoryVault()..values['offline'] = 'synthetic',
      coordinator: coordinator,
      requestFactory: () => _Request(requests),
    );
    try {
      final estimate = await controller.estimate(book);
      final job = await controller.prepare(estimate, mode: 'full');
      await controller.start(job);
      await controller.waitForIdle();
      expect(requests.length, 2);
      expect(
        requests.first.first['content'],
        allOf(contains('别名'), contains('势力')),
      );
      final rows = await store
          .customSelect(
            'SELECT kind,name FROM analysis_facts ORDER BY output_id,ordinal',
          )
          .get();
      expect(rows.map((r) => r.read<String>('kind')), ['别名', '势力', '势力']);
      await store.markRead(book, [const SourceRange(0, first.length)]);
      final access = RecallAccess(
        bookId: book,
        position: first.length,
        historical: false,
      );
      final byAlias = await store.searchAnalysis(access, '阿舟');
      expect(byAlias, hasLength(1));
      expect(byAlias.single.facts.first['name'], '阿舟');
      expect(byAlias.single.source.text, first);
      final byFaction = await store.searchAnalysis(access, '青岚门');
      expect(byFaction, hasLength(1));
      expect(byFaction.single.facts.last['kind'], '势力');
      expect(await store.searchAnalysis(access, '星河会'), isEmpty);
      expect(
        requests.length,
        2,
        reason:
            'Looking up existing aliases never schedules another AI request',
      );
    } finally {
      controller.pause(immediately: true);
      await controller.waitForIdle();
      controller.dispose();
      await store.close();
    }
  });
}
