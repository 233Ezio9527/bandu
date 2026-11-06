import 'package:bandu_reader/core/epub_source.dart';
import 'package:bandu_reader/core/epub_presentation.dart';
import 'package:bandu_reader/core/read_scope.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/core/text_filter_policy.dart';
import 'package:bandu_reader/data/chapter_rules.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late ReaderStore store;
  setUp(() => store = ReaderStore.forTest(NativeDatabase.memory()));
  tearDown(() => store.close());
  Future<BookEntry> fixture({bool epub = false}) async {
    final id = await store.addBook(
      '手动目录',
      epub ? '/synthetic.epub' : '/synthetic.txt',
    );
    await store.addBlocks(id, [const TextBlock(0, 0, '甲乙👨‍👩‍👧‍👦丙丁戊己庚辛壬癸')]);
    final book = (await store.books()).single;
    await store.addChapters(id, [
      ChapterEntry('第一章', epub ? 'a.xhtml' : '', 0, book.units),
    ]);
    await store.setState(id, 'ready');
    return (await store.books()).single;
  }

  for (final epub in [false, true]) {
    test(
      'split, rename, merge and undo retain canonical anchors for ${epub ? 'EPUB' : 'TXT'}',
      () async {
        final book = await fixture(epub: epub);
        final original = (await store.selection(book.id, 0, book.units)).text;
        final split = original.indexOf('丙');
        final quote = await store.selection(book.id, split, split + 2);
        await store.saveQuote(quote);
        await store.markRead(book.id, [SourceRange(split, split + 2)]);
        await store.saveReadingState(
          book.id,
          ReadingState(offset: split + 1, fontSize: 25),
        );
        await store.splitChapter(
          book,
          (await store.chapters(book.id)).single,
          split,
          '第二章',
        );
        var chapters = await store.chapters(book.id);
        expect(chapters.map((c) => c.ordinal), [0, 1]);
        expect(chapters.map((c) => [c.start, c.end]), [
          [0, split],
          [split, book.units],
        ]);
        expect((await store.readingState(book.id)).chapterOrdinal, 1);
        await store.renameChapter(book, chapters.last, '桥边');
        expect((await store.analysisOptions(book.id)).revision, greaterThan(1));
        expect((await store.chapters(book.id)).last.title, '桥边');
        chapters = await store.chapters(book.id);
        await store.mergeChapterWithNext(book, chapters.first);
        expect((await store.chapters(book.id)).single.end, book.units);
        expect(await store.undoChapterPreview(book), true);
        expect((await store.chapters(book.id)).map((c) => c.title), [
          '第一章',
          '桥边',
        ]);
        expect((await store.readingState(book.id)).offset, split + 1);
        expect((await store.readingState(book.id)).fontSize, 25);
        expect((await store.readingState(book.id)).chapterOrdinal, 1);
        expect((await store.selection(book.id, 0, book.units)).text, original);
        expect((await store.quotes(book.id)).single.text, quote.text);
        expect((await store.readStatistics(book.id)).units, 2);
        expect((await store.usageTotals()).attempts, 0);
      },
    );
  }

  test('invalid grapheme split, stale entry and final merge leave the directory intact', () async {
    final book = await fixture(), entry = (await store.chapters(1)).single;
    await expectLater(
      store.splitChapter(book, entry, 3, '坏位置'),
      throwsArgumentError,
    );
    await expectLater(
      store.splitChapter(book, entry, 4, '坏位置'),
      throwsArgumentError,
    );
    await expectLater(
      store.splitChapter(book, entry, entry.end, '坏位置'),
      throwsArgumentError,
    );
    await expectLater(
      store.mergeChapterWithNext(book, entry),
      throwsStateError,
    );
    await expectLater(
      store.renameChapter(book, entry, '换\n行'),
      throwsArgumentError,
    );
    expect(await store.hasChapterUndo(book.id), false);
    await store.renameChapter(book, entry, '已改名');
    await expectLater(
      store.renameChapter(book, entry, '过期操作'),
      throwsStateError,
    );
    expect((await store.chapters(book.id)).single.title, '已改名');
    expect(await store.undoChapterPreview(book), true);
    expect((await store.chapters(book.id)).single.title, '第一章');
  });

  test(
    'editing a filtered title keeps hidden text out of the visible directory',
    () async {
      final book = await fixture();
      await store.saveTextFilters(book.id, [const TextFilterRule('第一')]);
      final entry = (await store.chapters(book.id)).single;
      expect(entry.title, '章');
      await store.renameChapter(book, entry, '桥边');
      expect((await store.chapters(book.id)).single.title, '桥边');
      await store.undoChapterPreview(book);
      expect((await store.chapters(book.id)).single.title, '章');
    },
  );

  test('EPUB image source markers cannot be split internally', () async {
    final book = await fixture(epub: true);
    await store.addPresentation(book.id, [
      const EpubRun(0, 2, EpubStyle(), image: 'cover.png'),
    ]);
    await expectLater(
      store.splitChapter(
        book,
        (await store.chapters(book.id)).single,
        1,
        '图片内',
      ),
      throwsArgumentError,
    );
    expect((await store.chapters(book.id)).length, 1);
    expect(await store.hasChapterUndo(book.id), false);
  });

  test('middle split and merge renumber multiple later chapters without collisions', () async {
    final book = await fixture();
    final first = (await store.chapters(book.id)).single;
    final split = (await store.selection(
      book.id,
      0,
      book.units,
    )).text.indexOf('丙');
    await store.splitChapter(book, first, split, '第二章');
    await store.splitChapter(
      book,
      (await store.chapters(book.id)).last,
      split + 2,
      '第三章',
    );
    await store.splitChapter(
      book,
      (await store.chapters(book.id)).first,
      1,
      '插入章',
    );
    expect((await store.chapters(book.id)).map((c) => c.ordinal), [0, 1, 2, 3]);
    await store.mergeChapterWithNext(
      book,
      (await store.chapters(book.id)).first,
    );
    final chapters = await store.chapters(book.id);
    expect(chapters.map((c) => c.ordinal), [0, 1, 2]);
    expect(chapters.map((c) => c.title), ['第一章', '第二章', '第三章']);
    expect(chapters.last.end, book.units);
  });
}
