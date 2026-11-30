import 'dart:convert';

enum RelationshipKind { character, event }

class GraphCitation {
  const GraphCitation(this.bookId, this.start, this.end, this.text);

  final int bookId, start, end;
  final String text;
}

class RelationshipNode {
  const RelationshipNode(
    this.id,
    this.name,
    this.kind,
    this.isProtagonist,
    this.sources, {
    this.aliases = const [],
  });

  final List<String> aliases;
  final String id, name;
  final RelationshipKind kind;
  final bool isProtagonist;
  final List<GraphCitation> sources;
}

class RelationshipEdge {
  const RelationshipEdge(
    this.from,
    this.to,
    this.label,
    this.triggerId,
    this.sources,
  );

  final String from, to, label;
  final String? triggerId;
  final List<GraphCitation> sources;
}

class RelationshipGraph {
  const RelationshipGraph({this.nodes = const [], this.edges = const []});

  final List<RelationshipNode> nodes;
  final List<RelationshipEdge> edges;
}

class RelationshipFragment {
  RelationshipFragment._(this.nodes, this.edges, this.payload, this._aliases);
  final List<({String owner, String alias, GraphCitation source})> _aliases;

  final List<RelationshipNode> nodes;
  final List<RelationshipEdge> edges;
  final Map<String, dynamic> payload;

  static Map<String, dynamic> decode(String output) {
    var json = output.trim();
    if (json.startsWith('```') && json.endsWith('```')) {
      final newline = json.indexOf('\n');
      if (newline > 0 &&
          [
            '```',
            '```json',
          ].contains(json.substring(0, newline).trim().toLowerCase())) {
        json = json.substring(newline + 1, json.length - 3).trim();
      }
    }
    final value = jsonDecode(json);
    if (value is! Map<String, dynamic>) {
      throw const FormatException('图谱应为 JSON 对象');
    }
    return value;
  }

  // Validate the quote and resolve its offsets locally. The model never assigns
  // source positions, and ambiguous repeated quotes need a longer excerpt.
  factory RelationshipFragment.verify(
    Map<String, dynamic> value, {
    required int bookId,
    required int start,
    required String text,
  }) {
    List<dynamic> rows(String key, int limit) {
      final items = value[key];
      if (items is! List || items.length > limit) {
        throw FormatException('图谱字段 $key 无效');
      }
      return items;
    }

    String field(dynamic input, int max, String label) {
      if (input is! String ||
          input.trim().isEmpty ||
          input.trim().length > max ||
          RegExp(r'[\x00-\x1f]').hasMatch(input.trim())) {
        throw FormatException('$label 无效');
      }
      return input.trim();
    }

    GraphCitation? citation(dynamic quote) {
      if (quote is! String || quote.trim().isEmpty || quote.length > 240) {
        return null;
      }
      final clean = quote.trim();
      final offset = text.indexOf(clean);
      if (offset < 0 || text.indexOf(clean, offset + 1) >= 0) return null;
      return GraphCitation(
        bookId,
        start + offset,
        start + offset + clean.length,
        clean,
      );
    }

    final aliases = <({String owner, String alias, GraphCitation source})>[];
    final nodes = <String, RelationshipNode>{};
    final ids = <String>{};
    final edges = <RelationshipEdge>[];
    final cleanNodes = <Map<String, Object?>>[],
        cleanEdges = <Map<String, Object?>>[];
    final nodeRows = rows('nodes', 24);
    for (final row in nodeRows) {
      if (row is! Map) throw const FormatException('人物或事件格式无效');
      final id = field(row['id'], 40, '节点标识');
      if (!ids.add(id)) throw const FormatException('图谱含重复节点标识');
      final name = field(row['name'], 80, '人物或事件名称');
      final kind = RelationshipKind.values
          .where((x) => x.name == row['kind'])
          .firstOrNull;
      if (kind == null) throw const FormatException('图谱节点类型无效');
      final source = citation(row['quote']);
      if (source == null) continue;
      // Keep only names actually attested by the excerpt. Distinct names are
      // never heuristically aliased across packets. Events retain occurrences.
      final person = kind == RelationshipKind.character;
      if (person && !source.text.contains(name)) continue;
      final globalId = person ? 'person:$name' : 'event:${source.start}:$name';
      final leading = person && row['protagonist'] == true;
      final lead = leading ? citation(row['leadQuote']) : null;
      final independent =
          lead != null &&
          lead.text.contains(name) &&
          (lead.end <= source.start || lead.start >= source.end);
      nodes[id] = RelationshipNode(globalId, name, kind, leading, [
        source,
        if (independent) lead,
      ]);
      final verifiedAliases = <Map<String, String>>[];
      if (person && row['aliases'] is List) {
        for (final aliasRow in (row['aliases'] as List).take(8)) {
          if (aliasRow is! Map || aliasRow['name'] is! String) continue;
          final alias = (aliasRow['name'] as String).trim();
          final evidence = citation(aliasRow['quote']);
          if (alias.isEmpty ||
              alias.length > 60 ||
              alias == name ||
              evidence == null) {
            continue;
          }
          if (!_namesAlias(name, alias, evidence.text)) continue;
          aliases.add((owner: globalId, alias: alias, source: evidence));
          verifiedAliases.add({'name': alias, 'quote': evidence.text});
        }
      }
      cleanNodes.add({
        'id': id,
        if (verifiedAliases.isNotEmpty) 'aliases': verifiedAliases,
        'kind': kind.name,
        'name': name,
        'protagonist': leading,
        if (independent) 'leadQuote': lead.text,
        'quote': source.text,
      });
    }
    final edgeRows = rows('edges', 36);
    for (final row in edgeRows) {
      if (row is! Map) throw const FormatException('关系格式无效');
      final a = nodes[row['from']], b = nodes[row['to']];
      final source = citation(row['quote']);
      if (a == null || b == null || a.id == b.id || source == null) continue;
      if ([a, b].any(
        (n) =>
            n.kind == RelationshipKind.character &&
            !source.text.contains(n.name),
      )) {
        continue;
      }
      final label = field(row['label'], 64, '关系名称');
      final trigger = nodes[row['trigger']];
      if (row['trigger'] != null && trigger?.kind != RelationshipKind.event) {
        continue;
      }
      edges.add(RelationshipEdge(a.id, b.id, label, trigger?.id, [source]));
      cleanEdges.add({
        'from': row['from'],
        'to': row['to'],
        'label': label,
        'trigger': row['trigger'],
        'quote': source.text,
      });
    }
    if (nodes.isEmpty && (nodeRows.isNotEmpty || edgeRows.isNotEmpty)) {
      throw const FormatException('图谱缺少可核对的原文引用');
    }
    return RelationshipFragment._(nodes.values.toList(), edges, {
      'nodes': cleanNodes,
      'edges': cleanEdges,
    }, aliases);
  }
}

bool _namesAlias(String name, String alias, String quote) {
  // Restrict the join to a direct naming construction in one sentence.
  // Co-occurrence, comparisons and negated statements are insufficient.
  final subject = RegExp.escape(name), other = RegExp.escape(alias);
  const gap = r'[\s，,:：、（(“「『《]*';
  const marker = r'(?:又名|别名|别称|化名|绰号|外号|代号|乳名|笔名)';
  return RegExp('$subject$gap(?:的)?$marker(?:是|为|叫|叫作|叫做)?$gap$other')
          .hasMatch(quote) ||
      RegExp('$other$gap(?:本名|原名|真名)(?:是|为|叫)?$gap$subject').hasMatch(quote);
}

class _PersonOrEvent {
  _PersonOrEvent(this.first);
  final RelationshipNode first;
  final sources = <(int, int), GraphCitation>{};
  final leadingPackets = <int>{};
  bool explicitLead = false;
}

/// Equal names refer to one character in a book. Events and changed relations
/// keep their own occurrence/trigger so a later reversal cannot erase history.
class RelationshipMerger {
  final _nodes = <String, _PersonOrEvent>{};
  final _aliases = <String, Map<String, Map<(int, int), GraphCitation>>>{};
  final _edges =
      <(String, String, String, String?), Map<(int, int), GraphCitation>>{};

  void add(RelationshipFragment part, {required int packetStart}) {
    for (final node in part.nodes) {
      final entry = _nodes.putIfAbsent(node.id, () => _PersonOrEvent(node));
      for (final source in node.sources) {
        entry.sources[(source.start, source.end)] = source;
      }
      if (node.isProtagonist) {
        entry.leadingPackets.add(packetStart);
        // For indirect narrative evidence require corroboration across passages.
        entry.explicitLead |=
            node.sources.length > 1 ||
            RegExp(r'主人公|主人翁|主角').hasMatch(node.sources.first.text);
      }
    }
    for (final claim in part._aliases) {
      final named = _aliases.putIfAbsent('person:${claim.alias}', () => {});
      final proof = named.putIfAbsent(claim.owner, () => {});
      proof[(claim.source.start, claim.source.end)] = claim.source;
    }
    for (final edge in part.edges) {
      final key = (edge.from, edge.to, edge.label, edge.triggerId);
      final source = edge.sources.single;
      _edges.putIfAbsent(key, () => {})[(source.start, source.end)] = source;
    }
  }

  RelationshipGraph finish() {
    // Resolve only unambiguous explicit names. Do not let a later occurrence
    // choose between different owners, or establish a name through a cycle.
    final canonical = <String, String>{};
    String resolve(String id) => canonical.putIfAbsent(id, () {
      var current = id;
      final visited = <String>{};
      while (_aliases[current]?.length == 1) {
        if (!visited.add(current)) return id;
        current = _aliases[current]!.keys.single;
      }
      return current;
    });
    final merged = <String, _PersonOrEvent>{};
    for (final entry in _nodes.entries) {
      final id = resolve(entry.key);
      final target = merged.putIfAbsent(
        id,
        () => _PersonOrEvent(_nodes[id]!.first),
      );
      target.sources.addAll(entry.value.sources);
      target.leadingPackets.addAll(entry.value.leadingPackets);
      target.explicitLead |= entry.value.explicitLead;
    }
    final names = <String, List<String>>{};
    for (final entry in _aliases.entries) {
      final id = resolve(entry.key);
      if (id == entry.key) continue;
      names
          .putIfAbsent(id, () => [])
          .add(entry.key.substring('person:'.length));
      merged[id]!.sources.addAll(entry.value.values.single);
    }
    final links =
        <(String, String, String, String?), Map<(int, int), GraphCitation>>{};
    for (final entry in _edges.entries) {
      final from = resolve(entry.key.$1), to = resolve(entry.key.$2);
      if (from == to) continue;
      final key = (from, to, entry.key.$3, entry.key.$4);
      links.putIfAbsent(key, () => {}).addAll(entry.value);
    }
    return RelationshipGraph(
      nodes: List.unmodifiable(
        merged.entries.map(
          (e) => RelationshipNode(
            e.key,
            e.value.first.name,
            e.value.first.kind,
            e.value.explicitLead || e.value.leadingPackets.length >= 2,
            List.unmodifiable(e.value.sources.values),
            aliases: List.unmodifiable(names[e.key] ?? const []),
          ),
        ),
      ),
      edges: List.unmodifiable(
        links.entries.map(
          (e) => RelationshipEdge(
            e.key.$1,
            e.key.$2,
            e.key.$3,
            e.key.$4,
            List.unmodifiable(e.value.values),
          ),
        ),
      ),
    );
  }
}
