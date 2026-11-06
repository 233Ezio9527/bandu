import 'package:bandu_reader/data/schema_version.dart';

import 'dart:io';

import 'package:bandu_reader/core/pdf_text.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/migration_snapshot.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

import 'helpers/legacy_schema.dart';

void main() {
  test('schema 13 snapshot preserves the old library and adds PDF text coordinates without changing existing sources', () async {
    final root = await Directory.systemTemp.createTemp('bandu-pdf-upgrade-');
    ReaderStore? store;
    try {
      final path = p.join(root.path, 'reader.sqlite');
      final pdfPath = p.join(root.path, 'readonly-source.pdf');
      store = ReaderStore(File(path));
      final textId = await store.addBook('原有小说', 'original.txt');
      await store.addBlocks(textId, [const TextBlock(0, 0, '银狐💡过桥。')]);
      await store.saveReadingState(
        textId,
        const ReadingState(offset: 4, fontSize: 22),
      );
      final quote = await store.selection(textId, 0, 4);
      await store.saveQuote(quote);
      final pdfId = await store.addBook('原有只读 PDF', pdfPath, kind: 'pdf');
      await store.close();
      store = null;
      final old = sqlite3.open(path);
      removeFutureFixtureTables(old, 13);
      old.execute('PRAGMA user_version=13');
      old.close();
      final saved = (await snapshotBeforeUpgrade(path))!;
      final snapshot = sqlite3.open(saved, mode: OpenMode.readOnly);
      try {
        expect(snapshot.select('PRAGMA user_version').single.values.single, 13);
        expect(
          snapshot.select(
            "SELECT name FROM sqlite_master WHERE name IN ('pdf_documents','pdf_pages')",
          ),
          isEmpty,
        );
        expect(
          snapshot.select('SELECT path FROM books WHERE id=?', [
            pdfId,
          ]).single['path'],
          pdfPath,
        );
      } finally {
        snapshot.close();
      }
      store = ReaderStore(File(path));
      expect((await store.readingState(textId)).offset, 4);
      expect((await store.readingState(textId)).fontSize, 22);
      expect((await store.quotes(textId)).single.text, quote.text);
      expect((await store.selection(textId, 0, 7)).text, '银狐💡过桥。');
      expect(await store.pdfIndexState(pdfId), isNull);
      await store.preparePdfIndex(pdfId, pdfPath, 2);
      await store.appendPdfPage(
        pdfId,
        pdfPath,
        PdfCanonicalPage(
          ordinal: 0,
          start: 0,
          text: 'PDF 第一页',
          width: 600,
          height: 800,
          rotation: 0,
        ),
      );
      expect((await store.pdfIndexState(pdfId))!.indexed, 1);
      expect((await store.readStatistics(pdfId)).units, 0);
      expect(
        (await store.customSelect('PRAGMA user_version').getSingle())
            .data
            .values
            .single,
        readerSchemaVersion,
      );
      expect((await store.readingState(textId)).offset, 4);
    } finally {
      await store?.close();
      await root.delete(recursive: true);
    }
  });
}
