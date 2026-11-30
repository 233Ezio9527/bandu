import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/ai/chat_client.dart';
import 'package:bandu_reader/ai/key_vault.dart';
import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/ai/work_coordinator.dart';
import 'package:bandu_reader/core/read_scope.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/graph/graph_source.dart';
import 'package:bandu_reader/graph/relationship_graph.dart';
import 'package:bandu_reader/graph/relationship_material.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

const first = '林舟交给方平一封信。', second = '方平在镇口与林舟分别。', last = '未读的真相。';

Map<String, dynamic> person(
  String id,
  String name,
  String quote, {
  bool lead = false,
}) => {
  'id': id,
  'name': name,
  'kind': 'character',
  'quote': quote,
  'protagonist': lead,
};
Map<String, dynamic> sample(String quote) => {
  'nodes': [
    person('p', '林舟', quote, lead: true),
    person('b', '方平', quote),
    {'id': 'e', 'kind': 'event', 'name': '交接信件', 'quote': quote},
  ],
  'edges': [
    {'from': 'p', 'to': 'b', 'label': '托付信件', 'trigger': 'e', 'quote': quote},
    {'from': 'p', 'to': 'e', 'label': '参与', 'quote': quote},
  ],
};

class _Vault implements KeyVault {
  @override
  Future<String?> read(String id) async => 'unit-test-key';
  @override
  Future<void> write(String id, String value) async {}
  @override
  Future<void> delete(String id) async {}
}

class _Mock extends ChatRequest {
  _Mock(this.respond);
  final Future<String> Function(List<Map<String, String>>) respond;
  @override
  Stream<ChatEvent> stream(
    ApiProfile profile,
    String key,
    List<Map<String, String>> messages, {
    Uri? testEndpoint,
  }) async* {
    yield ChatEvent(text: await respond(messages), finish: 'stop', usage: 7);
  }
}

void main() {
  test(
    'verified quote offsets, graph roles and triggering event stay grounded',
    () {
      final part = RelationshipFragment.verify(
        sample(first),
        bookId: 2,
        start: 5,
        text: first,
      );
      final graph = (RelationshipMerger()..add(part, packetStart: 5)).finish();
      final lin = graph.nodes.singleWhere((n) => n.name == '林舟');
      expect(lin.isProtagonist, isFalse);
      expect(lin.sources.single.start, 5);
      expect(lin.sources.single.end, 5 + first.length);
      final event = graph.nodes.singleWhere(
        (n) => n.kind == RelationshipKind.event,
      );
      expect(graph.edges.first.triggerId, event.id);
      expect(graph.edges.first.sources.single.text, first);
    },
  );
  test('unrelated or ambiguous quotes cannot support a graph', () {
    expect(
      () => RelationshipFragment.verify(
        sample(first),
        bookId: 2,
        start: 0,
        text: '别的文字',
      ),
      throwsFormatException,
    );
    expect(
      () => RelationshipFragment.verify(
        sample(first),
        bookId: 2,
        start: 0,
        text: first + first,
      ),
      throwsFormatException,
    );
    final unsupported = sample(first);
    (unsupported['edges'] as List).first['quote'] = '雨停了。';
    expect(
      RelationshipFragment.verify(
        unsupported,
        bookId: 2,
        start: 0,
        text: '$first雨停了。',
      ).edges,
      hasLength(1),
    );
    expect(
      RelationshipFragment.decode(
        '```json\n{"nodes":[],"edges":[]}\n```',
      )['nodes'],
      isEmpty,
    );
  });
  test(
    'multiple independent narrative passages corroborate an identified lead',
    () {
      final one = RelationshipFragment.verify(
        sample(first),
        bookId: 2,
        start: 0,
        text: first,
      );
      final two = RelationshipFragment.verify(
        {
          'nodes': [person('p', '林舟', second, lead: true)],
          'edges': [],
        },
        bookId: 2,
        start: first.length,
        text: second,
      );
      final merger = RelationshipMerger()
        ..add(one, packetStart: 0)
        ..add(one, packetStart: 0);
      expect(merger.finish().nodes.first.isProtagonist, isFalse);
      merger.add(two, packetStart: first.length);
      expect(merger.finish().nodes.first.isProtagonist, isTrue);
      expect(merger.finish().nodes.first.sources, hasLength(2));
    },
  );

  late Directory root;
  late ReaderStore store;
  late GraphSource source;
  late int id, ceiling;
  late RelationshipGraphController controller;
  late AiWorkCoordinator coordinator;
  late Future<String> Function(List<Map<String, String>>) respond;
  final sent = <List<Map<String, String>>>[];
  setUp(() async {
    root = await Directory.systemTemp.createTemp('bandu-relationship-test');
    store = ReaderStore.forTest(NativeDatabase.memory());
    id = await store.addBook('离线样本', '/mock.txt');
    const content = first + second + last;
    await store.addBlocks(id, [const TextBlock(0, 0, content)]);
    await store.setState(id, 'ready');
    await store.markRead(id, [const SourceRange(0, first.length)]);
    final repo = AiRepository(store);
    await repo.saveProfile(
      const ApiProfile(
        id: 'test',
        name: '离线',
        baseUrl: 'https://example.invalid',
        model: 'mock',
        isDefault: true,
        maxTokens: 1024,
        retries: 0,
      ),
    );
    source = GraphSource(store, root);
    coordinator = AiWorkCoordinator();
    ceiling = first.length;
    sent.clear();
    respond = (messages) async => jsonEncode(sample(first));
    controller = RelationshipGraphController(
      repository: repo,
      vault: _Vault(),
      coordinator: coordinator,
      source: source,
      bookId: id,
      readCeiling: () async => ceiling,
      loadSkill: () async => '测试规则',
      requestFactory: () => _Mock((messages) {
        sent.add(messages);
        return respond(messages);
      }),
    );
  });
  tearDown(() async {
    controller.dispose();
    await source.close();
    await store.close();
    await root.delete(recursive: true);
  });
  test('viewing is offline, explicit update sends only read text and records model usage', () async {
    await controller.load();
    expect(controller.message, isNull);
    expect(sent, isEmpty);
    expect(controller.hasPending, isTrue);
    await controller.generate();
    expect(controller.message, isNull);
    expect(sent.single.first['content'], contains('测试规则'));
    expect(sent.single.last['content'], contains(first));
    expect(sent.single.last['content'], isNot(contains(second)));
    expect(controller.graph.nodes, hasLength(3));
    expect(controller.processed, 1);
    expect((await store.usageTotals(bookId: id)).reportedTokens, 7);
    await controller.load();
    await controller.generate();
    expect(sent, hasLength(1));
    expect(controller.hasPending, isFalse);
    ceiling = 0;
    await controller.load();
    expect(controller.graph.nodes, isEmpty);
    expect(controller.hasReadContent, isFalse);
  });
  test('invalid next response keeps the existing graph and leaves the failed excerpt pending', () async {
    await controller.generate();
    await store.markRead(id, [
      SourceRange(first.length, first.length + second.length),
    ]);
    ceiling += second.length;
    respond = (_) async => 'invalid json';
    await controller.generate();
    expect(sent, hasLength(2));
    expect(sent.last.last['content'], isNot(contains(last)));
    expect(controller.message, isNotNull);
    expect(controller.graph.nodes, hasLength(3));
    expect(controller.hasPending, isTrue);
  });
  test(
    'cancel while queued prevents a transport call and keeps a pending excerpt',
    () async {
      final lease = await coordinator.acquire();
      try {
        final run = controller.generate();
        for (var i = 0; i < 500 && coordinator.waitingBackground == 0; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 5));
        }
        expect(coordinator.waitingBackground, 1);
        controller.cancel();
        await run;
        expect(sent, isEmpty);
        expect(controller.hasPending, isTrue);
      } finally {
        lease.release();
      }
    },
  );
  test('first packet may establish a lead with a separate verified narrative quotation', () {
    final data = sample(first);
    (data['nodes'] as List).first['leadQuote'] = second;
    final part = RelationshipFragment.verify(
      data,
      bookId: id,
      start: 0,
      text: first + second,
    );
    final merged = (RelationshipMerger()..add(part, packetStart: 0)).finish();
    expect(merged.nodes.first.isProtagonist, isTrue);
    expect(merged.nodes.first.sources.map((e) => e.start), [0, first.length]);
  });

  test(
    'two detail controllers cannot charge for the same pending work',
    () async {
      final received = Completer<void>(), response = Completer<String>();
      respond = (_) {
        received.complete();
        return response.future;
      };
      final another = RelationshipGraphController(
        repository: AiRepository(store),
        vault: _Vault(),
        coordinator: coordinator,
        source: source,
        bookId: id,
        readCeiling: () async => ceiling,
        loadSkill: () async => '规则',
        requestFactory: () => throw StateError('duplicate request'),
      );
      try {
        final running = controller.generate();
        await received.future;
        await another.generate();
        expect(another.message, contains('正在'));
        response.complete(jsonEncode(sample(first)));
        await running;
        expect(sent.length, 1);
        await another.load();
        expect(another.hasPending, isFalse);
      } finally {
        another.dispose();
      }
    },
  );

  test('shrinking reading permission during model output cannot publish or cache that result', () async {
    final received = Completer<void>(), response = Completer<String>();
    respond = (_) {
      received.complete();
      return response.future;
    };
    final running = controller.generate();
    await received.future;
    ceiling = 0;
    response.complete(jsonEncode(sample(first)));
    await running;
    expect(controller.graph.nodes, isEmpty);
    expect(controller.message, isNotNull);
    ceiling = first.length;
    await controller.load();
    expect(controller.hasPending, isTrue);
    expect(controller.graph.nodes, isEmpty);
  });
  test('explicit aliases aggregate nodes, occurrences and rewire edges', () {
    const declaration = '云初，代号青鸟，收到了信。';
    const next = '青鸟把信交给小羽。';
    final named = person('p', '云初', declaration)
      ..['aliases'] = [
        {'name': '青鸟', 'quote': declaration},
      ];
    final a = RelationshipFragment.verify(
      {
        'nodes': [named],
        'edges': [],
      },
      bookId: 1,
      start: 0,
      text: declaration,
    );
    final b = RelationshipFragment.verify(
      {
        'nodes': [person('a', '青鸟', next), person('b', '小羽', next)],
        'edges': [
          {'from': 'a', 'to': 'b', 'label': '传信', 'quote': next},
        ],
      },
      bookId: 1,
      start: declaration.length,
      text: next,
    );
    final graph =
        (RelationshipMerger()
              ..add(a, packetStart: 0)
              ..add(b, packetStart: declaration.length))
            .finish();
    final namedNode = graph.nodes.singleWhere((n) => n.name == '云初');
    expect(namedNode.aliases, ['青鸟']);
    expect(namedNode.sources, hasLength(2));
    expect(graph.nodes, hasLength(2));
    expect(graph.edges.single.from, namedNode.id);
    expect(graph.edges.single.to, 'person:小羽');
  });

  test(
    'co-occurrence and conflicting ownership do not merge distinct people',
    () {
      const declarations = ['云初，代号青鸟。', '小羽，代号青鸟。', '青鸟见过云初。'];
      final merger = RelationshipMerger();
      var start = 0;
      for (var i = 0; i < declarations.length; i++) {
        final q = declarations[i], name = ['云初', '小羽', '青鸟'][i];
        final node = person('p', name, q)
          ..['aliases'] = [
            {'name': i == 2 ? '云初' : '青鸟', 'quote': q},
          ];
        final part = RelationshipFragment.verify(
          {
            'nodes': [node],
            'edges': [],
          },
          bookId: 1,
          start: start,
          text: q,
        );
        merger.add(part, packetStart: start);
        start += q.length;
      }
      expect(merger.finish().nodes.map((n) => n.name), ['云初', '小羽', '青鸟']);
      expect(merger.finish().nodes.expand((n) => n.aliases), isEmpty);
    },
  );
  test('cyclic alias claims retain separate nodes', () {
    final merger = RelationshipMerger();
    for (final pair in [('云初', '小羽'), ('小羽', '云初')]) {
      final q = '${pair.$1}，化名${pair.$2}。';
      final part = RelationshipFragment.verify(
        {
          'nodes': [
            person('p', pair.$1, q)
              ..['aliases'] = [
                {'name': pair.$2, 'quote': q},
              ],
          ],
          'edges': [],
        },
        bookId: 1,
        start: 0,
        text: q,
      );
      merger.add(part, packetStart: 0);
    }
    final nodes = merger.finish().nodes;
    expect(nodes, hasLength(2));
    expect(nodes.expand((n) => n.aliases), isEmpty);
  });
}
