import 'package:flutter_test/flutter_test.dart';
import 'package:bandu_reader/core/text_blocks.dart';

void main() {
  test(
    'incremental blocks round-trip UTF-16 and preserve grapheme boundaries',
    () {
      const unit = '第一段中文。👩🏽‍🚀e\u0301\r\n第二段。\n\n';
      final source = unit * 2000;
      final assembler = BlockAssembler(targetUnits: 128);
      final blocks = <TextBlock>[];
      for (var offset = 0; offset < source.length; offset += 7) {
        blocks.addAll(
          assembler.add(
            source.substring(offset, (offset + 7).clamp(0, source.length)),
          ),
        );
      }
      blocks.addAll(assembler.finish());
      expect(blocks.map((b) => b.text).join(), source);
      var position = 0;
      for (final block in blocks) {
        expect(block.start, position);
        expect(block.text.length, lessThanOrEqualTo(128));
        expect(
          block.text.codeUnitAt(0),
          isNot(inInclusiveRange(0xdc00, 0xdfff)),
        );
        position = block.end;
      }
      expect(position, source.length);
      expect(assembler.peakPendingUnits, lessThanOrEqualTo(384));
    },
  );

  test('20 million unit line stays bounded without newline delimiters', () {
    final assembler = BlockAssembler();
    var total = 0;
    var count = 0;
    final chunk = '字' * 64000;
    for (var i = 0; i < 313; i++) {
      for (final block in assembler.add(chunk)) {
        total += block.text.length;
        count++;
      }
    }
    for (final block in assembler.finish()) {
      total += block.text.length;
      count++;
    }
    expect(total, 20032000);
    expect(count, greaterThan(4000));
    expect(assembler.peakPendingUnits, lessThanOrEqualTo(12288));
  });

  test(
    'cross-block and reverse selection share one canonical source range',
    () {
      const window = ReadingWindow(9, [
        TextBlock(3, 100, '第一段\n'),
        TextBlock(4, 104, '第二段😀尾'),
      ]);
      final selected = window.select(9, 2);
      expect(selected.text, '段\n第二段😀');
      expect(selected.start, 102);
      expect(selected.end, 109);
      expect(() => window.select(-1, 5), throwsRangeError);
    },
  );
}
