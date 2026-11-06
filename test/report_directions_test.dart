import 'package:bandu_reader/reports/directions.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('default directions preserve the existing exact report preference', () {
    expect(composeReportDirections({reportDirections.first}, ''), '情节、人物与关系');
  });
  test('multiple directions retain custom input and stable preset order', () {
    expect(composeReportDirections({'语言、文风与典故'}, '解释典故'), '语言、文风与典故；解释典故');
    expect(
      composeReportDirections({
        reportDirections[2],
        reportDirections[0],
      }, '  重点看动物生态  '),
      '情节、人物与关系；结构节奏、隐喻与伏笔；重点看动物生态',
    );
    expect(composeReportDirections({}, '只分析语言'), '只分析语言');
  });
  test(
    'empty, unknown and oversized combined directions fail before preparation',
    () {
      expect(() => composeReportDirections({}, '  '), throwsFormatException);
      expect(
        () => composeReportDirections({'unknown'}, ''),
        throwsFormatException,
      );
      expect(
        () => composeReportDirections({reportDirections.first}, '字' * 4000),
        throwsFormatException,
      );
      expect(composeReportDirections({}, '字' * 4000).length, 4000);
    },
  );
}
