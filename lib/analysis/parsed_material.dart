import 'dart:convert';

import 'estimate.dart';
import 'source_packets.dart';

class AnalysisFact {
  const AnalysisFact(
    this.kind,
    this.name,
    this.text,
    this.quote,
    this.inferred,
  );
  final String kind, name, text, quote;
  final bool inferred;
  Map<String, Object> toJson() => {
    'kind': kind,
    'name': name,
    'text': text,
    'quote': quote,
    'certainty': inferred ? 'inference' : 'explicit',
  };
}

/// The caller stores the entire input packet as conservative provenance.
/// A matching quotation establishes a textual anchor, not semantic truth.
class ParsedMaterial {
  const ParsedMaterial(this.summary, this.facts);
  final String summary;
  final List<AnalysisFact> facts;
  Map<String, Object> toJson() => {
    'summary': summary,
    'facts': facts.map((f) => f.toJson()).toList(),
  };

  factory ParsedMaterial.parse(String output, AnalysisPacket packet) {
    if (output.length > 24000) throw const FormatException('解析输出过长，未应用资料');
    var json = output.trim();
    if (json.startsWith('```')) {
      final newline = json.indexOf('\n');
      final header = newline < 0
          ? ''
          : json.substring(0, newline).trim().toLowerCase();
      if (!['```', '```json'].contains(header) || !json.endsWith('\n```')) {
        throw const FormatException('解析输出格式无效，未应用资料');
      }
      json = json.substring(newline + 1, json.length - 3).trim();
    }
    _checkDepth(json);
    final value = jsonDecode(json);
    if (value is! Map ||
        value.keys.any((key) => !['summary', 'facts'].contains(key))) {
      throw const FormatException('解析结果字段无效');
    }
    final summary = _text(value['summary'], 300, paragraphs: true);
    final raw = value['facts'];
    if (raw is! List || raw.length > 8) {
      throw const FormatException('每段解析最多8条资料');
    }
    final facts = <AnalysisFact>[],
        seen = <String>{},
        visible = packet.source.displayText;
    for (final item in raw) {
      if (item is! Map ||
          item.keys.any(
            (key) =>
                !['kind', 'name', 'text', 'quote', 'certainty'].contains(key),
          )) {
        throw const FormatException('解析资料字段无效');
      }
      final kind = _text(item['kind'], 8),
          name = _text(item['name'], 40),
          text = _text(item['text'], 100, paragraphs: true),
          quote = _text(item['quote'], 80, paragraphs: true, trim: false);
      final certainty = item['certainty'];
      if (!analysisKinds.contains(kind) ||
          !['explicit', 'inference'].contains(certainty) ||
          name.isEmpty ||
          text.isEmpty ||
          quote.trim().isEmpty ||
          !visible.contains(quote)) {
        throw const FormatException('资料缺少有效原文引文，未应用本段结果');
      }
      // Foreshadowing is a hypothesis even if the model labels it explicit.
      final fact = AnalysisFact(
        kind,
        name,
        text,
        quote,
        certainty == 'inference' || kind == '伏笔',
      );
      if (seen.add(jsonEncode(fact.toJson()))) facts.add(fact);
    }
    if (summary.isEmpty && facts.isEmpty) throw const FormatException('解析结果为空');
    return ParsedMaterial(summary, List.unmodifiable(facts));
  }
}

String _text(
  dynamic value,
  int maximum, {
  bool paragraphs = false,
  bool trim = true,
}) {
  if (value is! String || value.length > maximum) {
    throw const FormatException('解析文字字段超限或无效');
  }
  for (var i = 0; i < value.length; i++) {
    final c = value.codeUnitAt(i);
    if ((c < 32 && !(paragraphs && [9, 10, 13].contains(c))) || c == 127) {
      throw const FormatException('解析文字包含无效控制字符');
    }
    if (c >= 0xd800 && c <= 0xdbff) {
      if (i + 1 >= value.length ||
          value.codeUnitAt(i + 1) < 0xdc00 ||
          value.codeUnitAt(i + 1) > 0xdfff) {
        throw const FormatException('解析文字包含无效组合字符');
      }
      i++;
    } else if (c >= 0xdc00 && c <= 0xdfff) {
      throw const FormatException('解析文字包含无效组合字符');
    }
  }
  return trim ? value.trim() : value;
}

void _checkDepth(String value) {
  var depth = 0, inString = false, escaped = false;
  for (final c in value.codeUnits) {
    if (inString) {
      if (escaped) {
        escaped = false;
      } else if (c == 92) {
        escaped = true;
      } else if (c == 34) {
        inString = false;
      }
    } else if (c == 34) {
      inString = true;
    } else if (c == 123 || c == 91) {
      if (++depth > 16) throw const FormatException('解析结果嵌套过深');
    } else if (c == 125 || c == 93) {
      if (--depth < 0) throw const FormatException('解析结果结构无效');
    }
  }
  if (inString || depth != 0) throw const FormatException('解析结果不完整');
}
