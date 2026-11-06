import 'dart:convert';

import 'package:bandu_reader/analysis/parsed_material.dart';
import 'package:bandu_reader/analysis/source_packets.dart';
import 'package:bandu_reader/core/read_scope.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const packet = AnalysisPacket(SourceSelection(1, 0, 11, '银狐走过石桥，林舟等候'), 0);
  Map<String, Object> fact({
    String kind = '人物',
    String quote = '银狐走过石桥',
    String certainty = 'explicit',
  }) => {
    'kind': kind,
    'name': '银狐',
    'text': '走过石桥',
    'quote': quote,
    'certainty': certainty,
  };
  String document(
    List<Map<String, Object>> facts, {
    String summary = '银狐来到石桥。',
  }) => jsonEncode({'summary': summary, 'facts': facts});

  test(
    'validated quotations retain uncertainty and duplicate facts collapse',
    () {
      final result = ParsedMaterial.parse(
        document([fact(), fact(), fact(kind: '伏笔')]),
        packet,
      );
      expect(result.facts.length, 2);
      expect(result.facts.first.inferred, false);
      expect(result.facts.last.inferred, true);
      expect(result.facts.first.quote, '银狐走过石桥');
      expect(result.summary, '银狐来到石桥。');
      expect(jsonDecode(jsonEncode(result.toJson()))['facts'].length, 2);
    },
  );
  test('missing/filtered/foreign quotations, unknown kinds and extra fields reject the whole packet', () {
    expect(
      () => ParsedMaterial.parse(document([fact(quote: '银狐就是林舟')]), packet),
      throwsFormatException,
    );
    expect(
      () => ParsedMaterial.parse(document([fact(kind: '后文结局')]), packet),
      throwsFormatException,
    );
    expect(
      () =>
          ParsedMaterial.parse(document([fact(certainty: 'certain')]), packet),
      throwsFormatException,
    );
    final extra = fact()..['tool'] = 'execute';
    expect(
      () => ParsedMaterial.parse(document([extra]), packet),
      throwsFormatException,
    );
    const filtered = AnalysisPacket(
      SourceSelection(1, 0, 11, '银狐走过石桥，林舟等候', hidden: [SourceRange(0, 2)]),
      0,
    );
    expect(
      () => ParsedMaterial.parse(document([fact()]), filtered),
      throwsFormatException,
    );
  });
  test(
    'empty/truncated/oversized/deep/invalid-Unicode output remains unapplied',
    () {
      expect(
        () => ParsedMaterial.parse(document([], summary: ''), packet),
        throwsFormatException,
      );
      expect(
        () => ParsedMaterial.parse('{"summary":"未结束', packet),
        throwsFormatException,
      );
      expect(
        () => ParsedMaterial.parse('x' * 24001, packet),
        throwsFormatException,
      );
      expect(
        () => ParsedMaterial.parse('${'[' * 17}0${']' * 17}', packet),
        throwsFormatException,
      );
      expect(
        () => ParsedMaterial.parse(
          document(List.generate(9, (_) => fact())),
          packet,
        ),
        throwsFormatException,
      );
      expect(
        () => ParsedMaterial.parse(
          document([], summary: String.fromCharCode(0xd800)),
          packet,
        ),
        throwsFormatException,
      );
      expect(
        () => ParsedMaterial.parse(document([], summary: '\u0000'), packet),
        throwsFormatException,
      );
    },
  );
  test(
    'an exact JSON code fence is accepted but surrounding prose is rejected',
    () {
      final json = document([fact()]);
      expect(
        ParsedMaterial.parse('```json\n$json\n```', packet).facts.single.name,
        '银狐',
      );
      expect(
        ParsedMaterial.parse('```JSON\r\n$json\r\n```', packet).summary,
        isNotEmpty,
      );
      expect(
        () => ParsedMaterial.parse('以下是解析：$json', packet),
        throwsFormatException,
      );
      expect(
        () => ParsedMaterial.parse('```json\n$json\n```附言', packet),
        throwsFormatException,
      );
    },
  );
}
