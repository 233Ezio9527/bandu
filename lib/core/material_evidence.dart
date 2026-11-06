import 'read_scope.dart';
import 'text_blocks.dart';

const materialKinds = ['情节', '人物', '别名', '关系', '设定', '种族', '势力', '伏笔'];

class MaterialEvidence {
  MaterialEvidence._(this.outputId, this.source, this.summary, this.facts);
  final int outputId;

  /// The original filtered input used to produce this immutable version.
  final SourceSelection source;
  final String summary;
  final List<Map<String, String>> facts;

  factory MaterialEvidence.checked(
    int id,
    SourceSelection source,
    String summary,
    List<Map<String, String>> facts,
  ) {
    if (id < 1 ||
        source.bookId < 1 ||
        source.start < 0 ||
        source.end - source.start != source.text.length ||
        source.text.isEmpty ||
        source.text.length > 2048 ||
        summary.length > 300 ||
        facts.length > 8) {
      throw const FormatException('解析资料凭据无效');
    }
    var previous = source.start;
    for (final range in source.hidden) {
      if (range.start < previous ||
          range.end <= range.start ||
          range.end > source.end) {
        throw const FormatException('资料过滤范围无效');
      }
      previous = range.end;
    }
    for (final fact in facts) {
      bool text(String key, int max) =>
          fact[key] != null &&
          fact[key]!.trim().isNotEmpty &&
          fact[key]!.length <= max;
      if (fact.keys.any(
            (k) => !['kind', 'name', 'text', 'quote', 'certainty'].contains(k),
          ) ||
          !materialKinds.contains(fact['kind']) ||
          !text('name', 40) ||
          !text('text', 100) ||
          !text('quote', 80) ||
          !source.displayText.contains(fact['quote']!) ||
          !['explicit', 'inference'].contains(fact['certainty']) ||
          (fact['kind'] == '伏笔' && fact['certainty'] != 'inference')) {
        throw const FormatException('解析资料缺少有效出处');
      }
    }
    return MaterialEvidence._(
      id,
      source,
      summary,
      List.unmodifiable([
        for (final fact in facts) Map<String, String>.unmodifiable(fact),
      ]),
    );
  }

  int referenceIndex(List<SourceSelection> references) {
    final ref = references.indexWhere(
      (s) =>
          s.bookId == source.bookId &&
          s.start == source.start &&
          s.end == source.end &&
          s.text == source.text,
    );
    if (ref < 0) throw StateError('资料缺少原文凭据，未保存');
    return ref;
  }

  Map<String, Object> toJson(List<SourceSelection> references) {
    final ref = referenceIndex(references);
    return {
      'id': outputId,
      'ref': ref,
      'summary': summary,
      'facts': facts,
      'h': [
        for (final r in source.hidden)
          [r.start - source.start, r.end - source.start],
      ],
    };
  }

  factory MaterialEvidence.fromJson(
    Map<dynamic, dynamic> json,
    List<SourceSelection> references,
  ) {
    if (json.keys.any(
          (k) => !['id', 'ref', 'summary', 'facts', 'h'].contains(k),
        ) ||
        json['ref'] is! int ||
        json['id'] is! int ||
        json['summary'] is! String ||
        json['facts'] is! List ||
        json['h'] is! List) {
      throw const FormatException('资料快照字段无效');
    }
    final ref = json['ref'] as int,
        raw = json['facts'] as List,
        hidden = json['h'] as List;
    if (ref < 0 ||
        ref >= references.length ||
        raw.length > 8 ||
        hidden.length > 2048) {
      throw const FormatException('资料快照超限');
    }
    final source = references[ref], ranges = <SourceRange>[];
    for (final range in hidden) {
      if (range is! List ||
          range.length != 2 ||
          range[0] is! int ||
          range[1] is! int) {
        throw const FormatException('资料过滤快照无效');
      }
      ranges.add(
        SourceRange(
          source.start + (range[0] as int),
          source.start + (range[1] as int),
        ),
      );
    }
    return MaterialEvidence.checked(
      json['id'] as int,
      SourceSelection(
        source.bookId,
        source.start,
        source.end,
        source.text,
        hidden: ranges,
      ),
      json['summary'] as String,
      [for (final item in raw) Map<String, String>.from(item as Map)],
    );
  }
}
