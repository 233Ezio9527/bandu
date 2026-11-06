import 'dart:math';

import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/core/text_filter_policy.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/filter_preview.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

String normalized(String value, TextFilterRule rule) {
  var text = rule.ignoreWhitespace
      ? value.replaceAll(RegExp(r'\s', unicode: true), '')
      : value;
  if (!rule.caseSensitive) {
    text = text.replaceAllMapped(RegExp('[A-Z]'), (m) => m[0]!.toLowerCase());
  }
  return text;
}

int referenceCount(String source, TextFilterRule rule) {
  if (!rule.enabled) {
    return 0;
  }
  final text = normalized(source, rule), word = normalized(rule.text, rule);
  var from = 0, count = 0;
  while (true) {
    final at = text.indexOf(word, from);
    if (at < 0) {
      return count;
    }
    count++;
    from = at + 1;
  }
}

void main() {
  test('streaming counts agree with independent overlap reference across random input boundaries', () {
    final random = Random(14145),
        alphabet = ['a', 'A', 'b', 'B', '中', '文', '😀', ' ', '\n', '\t'];
    for (var sample = 0; sample < 150; sample++) {
      final chars = List.generate(
            500,
            (_) => alphabet[random.nextInt(alphabet.length)],
          ),
          words = <String>{};
      for (var j = 0; j < 12; j++) {
        final at = random.nextInt(450);
        final word = chars.skip(at).take(2 + random.nextInt(10)).join();
        if (word.trim().isNotEmpty) {
          words.add(word);
        }
      }
      final rules = [
        for (final w in words)
          TextFilterRule(
            w,
            enabled: random.nextInt(5) != 0,
            ignoreWhitespace: random.nextBool(),
            caseSensitive: random.nextBool(),
          ),
      ];
      final source = chars.join(), counter = TextFilterCounter(rules);
      var start = 0;
      while (start < source.length) {
        final end = (start + 1 + random.nextInt(37)).clamp(
          start,
          source.length,
        );
        counter.add(start, source.substring(start, end));
        start = end;
      }
      final result = counter.finish();
      expect(result.counts, [
        for (final r in rules) referenceCount(source, r),
      ], reason: 'sample $sample');
      expect(result.examples.length, lessThanOrEqualTo(80));
      for (final example in result.examples) {
        expect(
          normalized(
            source.substring(example.start, example.end),
            rules[example.rule],
          ),
          normalized(rules[example.rule].text, rules[example.rule]),
        );
      }
    }
    final dense = TextFilterCounter([
      const TextFilterRule('a'),
      const TextFilterRule('aa'),
      const TextFilterRule('aaa'),
    ]);
    dense.add(0, 'a' * 200000);
    expect(dense.finish().counts, [200000, 199999, 199998]);
    expect(dense.finish().examples.length, 20);
  });
  test('worker preview streams stored source, restricts default examples and preserves all rules until explicit save', () async {
    final store = ReaderStore.forTest(NativeDatabase.memory());
    addTearDown(store.close);
    final book = await store.addBook('预览', 'fixture.txt');
    final parts = ['前广 \n告链', '接后。广告链接。', '未读广告链接。'];
    var offset = 0;
    await store.addBlocks(book, [
      for (var i = 0; i < parts.length; i++)
        (() {
          final b = TextBlock(i, offset, parts[i]);
          offset = b.end;
          return b;
        })(),
    ]);
    await store.setState(book, 'ready');
    final rules = [const TextFilterRule('广告链接')];
    final result = await FilterPreviewJob().run(
      store,
      book,
      rules,
      permitted: (source) async => source.start < 10,
    );
    expect(result.counts, [3]);
    expect(result.examples.length, 3);
    expect(result.examples.first.source.text, '广 \n告链接');
    expect(result.examples.last.permitted, false);
    expect((await store.filterPolicy(book)).rules, isEmpty);
    expect((await store.readStatistics(book)).units, 0);
    expect((await store.selection(book, 0, offset)).text, parts.join());
  });
  test(
    'cancel and source changes fail without saving rules or reading state',
    () async {
      final store = ReaderStore.forTest(NativeDatabase.memory());
      addTearDown(store.close);
      final book = await store.addBook('取消', 'fixture.txt');
      await store.addBlocks(book, [const TextBlock(0, 0, '广告链接广告链接')]);
      await store.setState(book, 'ready');
      final cancelled = FilterPreviewJob()..cancel();
      await expectLater(
        cancelled.run(store, book, [
          const TextFilterRule('广告链接'),
        ], permitted: (_) async => true),
        throwsStateError,
      );
      var changed = false;
      await expectLater(
        FilterPreviewJob().run(
          store,
          book,
          [const TextFilterRule('广告链接')],
          permitted: (_) async {
            if (!changed) {
              changed = true;
              await store.customStatement(
                'UPDATE books SET units=units+1 WHERE id=?',
                [book],
              );
            }
            return true;
          },
        ),
        throwsStateError,
      );
      expect((await store.filterPolicy(book)).rules, isEmpty);
    },
  );
}
