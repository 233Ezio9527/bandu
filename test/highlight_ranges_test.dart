import 'package:bandu_reader/core/read_scope.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/highlight_ranges.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late ReaderStore store;
  late int id, other;
  setUp(() async {
    store = ReaderStore.forTest(NativeDatabase.memory());
    id = await store.addBook('范围查询', 'text.txt');
    other = await store.addBook('隔离', 'other.txt');
    await store.addBlocks(id, [TextBlock(0, 0, '字' * 10000)]);
    await store.setState(id, 'ready');
  });
  tearDown(() => store.close());
  test('every saved highlight is available beyond newest thirty and bounded keyset batches', () async {
    final expected = <SourceRange>[];
    for (var i = 0; i < 600; i++) {
      final a = i * 3;
      await store.customStatement(
        'INSERT INTO quotes(book_id,start,end,body) VALUES(?,?,?,?)',
        [id, a, a + 2, '字字'],
      );
      expected.add(SourceRange(a, a + 2));
    }
    final rows = await store.savedHighlightRanges(id, 0, 2000);
    expect(rows, expected);
    expect((await store.quotes(id)).length, 30);
    expect(await store.savedHighlightRanges(other, 0, 2000), isEmpty);
    expect((await store.readStatistics(id)).units, 0);
  });
  test('same-start keyset ties, overlaps, adjacency and clipping merge without retaining quote bodies', () async {
    for (var i = 0; i < 300; i++) {
      await store.customStatement(
        'INSERT INTO quotes(book_id,start,end,body) VALUES(?,?,?,?)',
        [id, 0, i + 1, ''],
      );
    }
    await store.customStatement(
      'INSERT INTO quotes(book_id,start,end,body) VALUES(?,?,?,?)',
      [id, 300, 310, ''],
    );
    await store.customStatement(
      'INSERT INTO quotes(book_id,start,end,body) VALUES(?,?,?,?)',
      [id, 400, 450, ''],
    );
    expect(await store.savedHighlightRanges(id, 137, 420), [
      const SourceRange(137, 310),
      const SourceRange(400, 420),
    ]);
    expect(await store.savedHighlightRanges(id, 310, 400), isEmpty);
    await store.customStatement('DELETE FROM quotes WHERE book_id=?', [id]);
    expect(await store.savedHighlightRanges(id, 0, 1000), isEmpty);
    await expectLater(
      store.savedHighlightRanges(id, -1, 2),
      throwsArgumentError,
    );
    await expectLater(
      store.savedHighlightRanges(id, 0, 262145),
      throwsArgumentError,
    );
  });
}
