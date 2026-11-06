import 'dart:io';

import 'package:bandu_reader/core/epub_navigation.dart';
import 'package:bandu_reader/data/book_import.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:flutter_test/flutter_test.dart';

import 'epub_ingest_test.dart' show fixture;
import 'epub_presentation_test.dart' show pixel;

void main() {
  test('EOF named anchors resolve to the last chapter without confusing zero-text covers', () async {
    final root = await Directory.systemTemp.createTemp('bandu-epub-boundary-');
    final owned = ReaderStore(File('${root.path}/reader.sqlite'));
    try {
      final file = await fixture(
        root,
        documents: [
          '<svg xmlns:xlink="http://www.w3.org/1999/xlink"><image xlink:href="../Images/cover.png"/></svg>',
          '<h1>正文</h1><p>银狐沿河前行，<a href="#end">跳到末尾</a>。</p><a name="end"/>',
        ],
        assets: {'OEBPS/Images/cover.png': pixel},
      );
      final id = (await BookImportJob(
        owned,
        Directory('${root.path}/originals'),
      ).run('边界.epub', file.openRead())).bookId!;
      final book = (await owned.books()).single;
      const target = EpubTarget('OEBPS/Text/第1.xhtml', 'end');
      final offset = (await owned.resolveEpubTarget(id, target))!;
      expect(offset, book.units);
      final chapter = await owned.epubChapterAt(id, target, offset);
      expect(chapter, isNotNull);
      expect(chapter!.path, 'OEBPS/Text/第1.xhtml');
      expect(chapter.end, book.units);
      final cover = await owned.epubChapterAt(
        id,
        const EpubTarget('OEBPS/Text/第0.xhtml'),
        0,
      );
      expect(cover, isNotNull);
      expect(cover!.start, cover.end);
      expect(cover.path, 'OEBPS/Text/第0.xhtml');
    } finally {
      await owned.close();
      await root.delete(recursive: true);
    }
  });
}
