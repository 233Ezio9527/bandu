import 'dart:convert';

import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/core/material_evidence.dart';
import 'package:bandu_reader/core/read_scope.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

const profile = ApiProfile(
  id: 'p',
  name: '离线',
  baseUrl: 'https://example.invalid',
  model: 'm',
);
void main() {
  const proof = SourceSelection(7, 0, 4, 'A广告B', hidden: [SourceRange(1, 3)]);
  const fact = {
    'kind': '设定',
    'name': '字母',
    'text': '两个字母相邻',
    'quote': 'AB',
    'certainty': 'explicit',
  };
  test('material snapshot preserves filtered quote evidence without duplicating raw source', () {
    final material = MaterialEvidence.checked(99, proof, '过滤后只有字母。', [fact]);
    final json = material.toJson([proof]);
    expect(json.containsKey('text'), false);
    final recovered = MaterialEvidence.fromJson(
      jsonDecode(jsonEncode(json)) as Map,
      [const SourceSelection(7, 0, 4, 'A广告B')],
    );
    expect(recovered.source.displayText, 'AB');
    expect(recovered.facts.single['quote'], 'AB');
    final value = AiExplanation(
      id: 1,
      source: const SourceSelection(7, 10, 12, '现在'),
      profile: profile,
      settings: const CompanionSettings(),
      created: DateTime(2026),
      recallSources: [proof],
      materials: [material],
      recallSearched: true,
    );
    final messages = attachRecall(
      explanationMessages(value.source, value.settings),
      value,
    );
    final sent = jsonDecode(messages.last['content']!) as Map;
    expect((sent['AI整理资料'] as List).single['原文依据'], 'R1');
    expect((sent['已读资料'] as List).single['原文'], 'AB');
    expect(messages.last['content'], isNot(contains('广告')));
    expect(messages.first['content'], contains('原文为准'));
    expect(() => material.toJson(const []), throwsStateError);
  });
  test('forged source references, quotations, certainty and oversized metadata are rejected', () {
    final json = MaterialEvidence.checked(99, proof, '摘要', [
      fact,
    ]).toJson([proof]);
    for (final bad in [
      {...json, 'id': 0},
      {...json, 'ref': 1},
      {...json, 'summary': 'x' * 301},
      {
        ...json,
        'h': [
          [0, 5],
        ],
      },
      {
        ...json,
        'facts': [
          {...fact, 'quote': '未读结局'},
        ],
      },
      {
        ...json,
        'facts': [
          {...fact, 'kind': '伏笔'},
        ],
      },
      {...json, 'extra': 'unknown'},
    ]) {
      expect(
        () => MaterialEvidence.fromJson(bad, [proof]),
        throwsA(isA<FormatException>()),
      );
    }
  });
  test('explanation persistence roundtrips parsed evidence, old records decode empty, and untracked references fail', () async {
    final store = ReaderStore.forTest(NativeDatabase.memory());
    try {
      final book = await store.addBook('快照', '/mock.txt');
      const text = '银狐回头。\n现在的段落。';
      await store.addBlocks(book, [const TextBlock(0, 0, text)]);
      final repository = AiRepository(store),
          selected = await store.selection(book, 6, text.length),
          old = await store.selection(book, 0, 5);
      var answer = await repository.create(
        selected,
        profile,
        const CompanionSettings(),
      );
      expect((await repository.byId(answer.id))!.materials, isEmpty);
      final material = MaterialEvidence.checked(88, old, '银狐曾经回头。', const []);
      answer = answer.update(
        recallSearched: true,
        recallSources: [old],
        materials: [material],
      );
      await repository.save(answer);
      final restored = (await repository.byId(answer.id))!;
      expect(restored.materials.single.summary, material.summary);
      expect(restored.materials.single.source.text, old.text);
      expect((await repository.provenanceFor(restored)).single.text, old.text);
      expect(
        () => repository.save(restored.update(recallSources: const [])),
        throwsStateError,
      );
      expect((await repository.byId(answer.id))!.materials.single.outputId, 88);
    } finally {
      await store.close();
    }
  });
}
