import 'package:bandu_reader/core/read_scope.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/core/epub_presentation.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/text_search.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late ReaderStore store;
  setUp(() => store = ReaderStore.forTest(NativeDatabase.memory()));
  tearDown(() => store.close());
  Future<int> book(List<String> bodies) async {
    final id = await store.addBook('测试', 'source.txt');
    var offset = 0;
    await store.addBlocks(id, [
      for (var i = 0; i < bodies.length; i++)
        (() {
          final b = TextBlock(i, offset, bodies[i]);
          offset = b.end;
          return b;
        })(),
    ]);
    await store.setState(id, 'ready');
    return id;
  }

  test('literal lookup spans canonical blocks, escapes regex, and retains exact UTF-16 coordinates', () async {
    final id = await book(['😀前文：银', '狐过桥。a.b A.B axb [章节]。']);
    final full = await store.selection(
      id,
      0,
      (await store.books()).single.units,
    );
    final page = await store.searchText(
      TextSearchAccess(bookId: id, position: 0, strict: false),
      '银狐过桥',
    );
    final hit = page.hits.single;
    expect(hit.start, full.text.indexOf('银狐'));
    expect(hit.end - hit.start, 4);
    expect((await store.selection(id, hit.start, hit.end)).text, '银狐过桥');
    expect(
      (await store.searchText(
        TextSearchAccess(bookId: id, position: 0, strict: false),
        'a.b',
      )).hits.length,
      2,
    );
    expect(
      (await store.searchText(
        TextSearchAccess(bookId: id, position: 0, strict: false),
        'a.b',
        caseSensitive: true,
      )).hits.length,
      1,
    );
    expect(
      (await store.searchText(
        TextSearchAccess(bookId: id, position: 0, strict: false),
        '[章节]',
      )).hits.length,
      1,
    );
  });
  test('strict hits and snippets never cross unread gaps or leak later historical content', () async {
    const text = '未读甲。银狐守桥。未读中段。银狐归来。未读尾部';
    final id = await book([text]);
    final first = text.indexOf('银狐守桥'), second = text.indexOf('银狐归来');
    await store.markRead(id, [
      SourceRange(first, first + 5),
      SourceRange(second, second + 5),
    ]);
    final access = TextSearchAccess(bookId: id, position: second - 1);
    final result = await store.searchText(access, '银狐');
    expect(result.hits.length, 1);
    expect(result.hits.single.excerpt.text, '银狐守桥。');
    expect((await store.searchText(access, '未读')).hits, isEmpty);
    final historical = await store.searchText(
      TextSearchAccess(bookId: id, position: first, historical: true),
      '银狐',
    );
    expect(historical.hits.length, 2);
    await store.clearRead(id);
    final visible = await store.searchText(
      TextSearchAccess(
        bookId: id,
        position: first,
        visible: [SourceRange(first, first + 5)],
      ),
      '银狐',
    );
    expect(visible.hits.single.start, first);
    expect(
      (await store.searchText(
        TextSearchAccess(bookId: id, position: text.length),
        '银狐',
      )).hits,
      isEmpty,
    );
  });
  test(
    'keyset pages are bounded and neither duplicate nor drop boundary matches',
    () async {
      final id = await book(List.generate(9, (_) => '银狐。' * 8));
      final access = TextSearchAccess(bookId: id, position: 0, strict: false);
      final starts = <int>[];
      int? cursor = 0;
      var rounds = 0;
      while (cursor != null) {
        final page = await store.searchText(
          access,
          '银狐',
          after: cursor,
          limit: 20,
        );
        expect(page.hits.length, lessThanOrEqualTo(20));
        starts.addAll(page.hits.map((h) => h.start));
        cursor = page.nextOffset;
        rounds++;
      }
      expect(rounds, 4);
      expect(starts, List.generate(72, (i) => i * 3));
    },
  );
  test('strict scan seeks sparse permitted ranges and skips wholly unread block batches', () async {
    final id = await book([...List.filled(100, '未读。' * 1000), '已读银狐过桥。']);
    final start = 300000;
    await store.markRead(id, [SourceRange(start, start + 7)]);
    var checks = 0;
    final result = await store.searchText(
      TextSearchAccess(bookId: id, position: start + 7),
      '银狐',
      cancelled: () => ++checks > 8,
    );
    expect(result.hits.single.start, start + 2);
    expect(checks, lessThanOrEqualTo(8));
  });
  test(
    'image placeholder metadata is excluded even without spoiler restrictions',
    () async {
      const text = '正文。[图片：银狐广告]。银狐出现';
      final id = await book([text]);
      final a = text.indexOf('['), z = text.indexOf(']') + 1;
      await store.addPresentation(id, [
        EpubRun(a, z, const EpubStyle(), image: 'cover.png'),
      ]);
      final page = await store.searchText(
        TextSearchAccess(bookId: id, position: 0, strict: false),
        '银狐',
      );
      expect(page.hits.length, 1);
      expect(page.hits.single.start, text.lastIndexOf('银狐'));
      expect(page.hits.single.excerpt.text, isNot(contains('广告')));
    },
  );
  test(
    'cancellation and invalid input never return partial results as completed',
    () async {
      final id = await book(['银狐。' * 100]);
      final access = TextSearchAccess(bookId: id, position: 0, strict: false);
      await expectLater(
        store.searchText(access, '银狐', cancelled: () => true),
        throwsStateError,
      );
      await expectLater(store.searchText(access, ''), throwsArgumentError);
      await expectLater(
        store.searchText(access, '银狐', limit: 1000),
        throwsArgumentError,
      );
      expect((await store.searchText(access, '没有匹配')).nextOffset, isNull);
    },
  );
}
