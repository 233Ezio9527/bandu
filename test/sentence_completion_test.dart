import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/core/text_filter_policy.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/sentence_completion.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late ReaderStore store;
  setUp(() => store = ReaderStore.forTest(NativeDatabase.memory()));
  tearDown(() => store.close());
  Future<int> book(List<String> blocks) async {
    final id = await store.addBook('合成原文', '/synthetic.txt');
    var start = 0;
    await store.addBlocks(id, [
      for (var i = 0; i < blocks.length; i++)
        (() {
          final block = TextBlock(i, start, blocks[i]);
          start = block.end;
          return block;
        })(),
    ]);
    await store.setState(id, 'ready');
    return id;
  }

  test('strict screen never reads or completes offscreen text', () async {
    const source = SourceSelection(-1, 0, 2, '半句');
    expect(
      await completeVisibleSentence(store, source, strict: true),
      same(source),
    );
  });

  test(
    'ordinary screen finishes exactly one sentence and its closing quote',
    () async {
      const text = '他说：“银狐正在桥边等候。”下一句不能带入。';
      final id = await book([text]);
      final source = await store.selection(id, 0, 8);
      final completed = await completeVisibleSentence(
        store,
        source,
        strict: false,
      );
      expect(completed.start, 0);
      expect(completed.text, '他说：“银狐正在桥边等候。”');
      expect(completed.end, completed.text.length);
      expect(completed.text, isNot(contains('下一句')));
    },
  );

  test(
    'complete final sentence stays exact even if more source follows',
    () async {
      final id = await book(['第一句。下一句。']);
      final source = await store.selection(id, 0, 4);
      expect(
        await completeVisibleSentence(store, source, strict: false),
        same(source),
      );
    },
  );

  test(
    'split blocks retain canonical UTF16 offsets and complete emoji',
    () async {
      const full = '序言。银狐👩‍🚀正在等你！后文。';
      final split = full.indexOf('等');
      final id = await book([full.substring(0, split), full.substring(split)]);
      final source = await store.selection(id, 3, 5);
      final result = await completeVisibleSentence(
        store,
        source,
        strict: false,
      );
      expect(result.text, full.substring(3, full.indexOf('！') + 1));
      expect(result.start, 3);
      expect(result.end, full.indexOf('！') + 1);
    },
  );

  test('completion never jumps over a filtered suffix', () async {
    final id = await book(['银狐正在秘密地点等候。下一句。']);
    await store.saveTextFilters(id, [const TextFilterRule('秘密地点')]);
    final source = await store.selection(id, 0, 4);
    expect(
      await completeVisibleSentence(store, source, strict: false),
      same(source),
    );
  });

  test('completion cannot cross a chapter boundary', () async {
    final id = await book(['第一章的末尾第二章。']);
    await store.customStatement('INSERT INTO chapters VALUES(?,?,?,?,?,?)', [
      id,
      0,
      '第一章',
      '',
      0,
      6,
    ]);
    await store.customStatement('INSERT INTO chapters VALUES(?,?,?,?,?,?)', [
      id,
      1,
      '第二章',
      '',
      6,
      10,
    ]);
    final source = await store.selection(id, 0, 4);
    expect(
      await completeVisibleSentence(store, source, strict: false),
      same(source),
    );
  });

  test('newline or EOF cannot authorize the following paragraph', () async {
    for (final text in ['未完的半句话\n下一段。', '未完的半句话']) {
      final id = await book([text]);
      final source = await store.selection(id, 0, 3);
      expect(
        await completeVisibleSentence(store, source, strict: false),
        same(source),
      );
    }
  });

  test('suffix beyond 512 UTF16 units stays unexpanded', () async {
    final body = '字' * 513;
    final id = await book(['前文$body。']);
    final source = await store.selection(id, 0, 2);
    expect(
      await completeVisibleSentence(store, source, strict: false),
      same(source),
    );
  });

  test('completion honors the total 32768-unit selection cap', () async {
    for (final suffix in ['字。', '字字。']) {
      final id = await book([('甲' * 32766) + suffix]);
      final source = await store.selection(id, 0, 32766);
      final result = await completeVisibleSentence(
        store,
        source,
        strict: false,
      );
      expect(result.text.length, suffix.length == 2 ? 32768 : 32766);
    }
  });
}
