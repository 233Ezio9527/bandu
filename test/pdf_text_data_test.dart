import 'package:bandu_reader/data/schema_version.dart';

import 'dart:io';

import 'package:bandu_reader/core/pdf_text.dart';
import 'package:bandu_reader/core/read_scope.dart';
import 'package:bandu_reader/data/library_backup.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  late Directory root;
  late ReaderStore store;
  late int id;
  late String original;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('bandu-pdf-index-');
    final originals = await Directory(p.join(root.path, 'originals')).create();
    original = (await File(
      'test/fixtures/pdf/mixed.pdf',
    ).copy(p.join(originals.path, 'source.pdf'))).path;
    store = ReaderStore.forTest(NativeDatabase.memory());
    id = await store.addBook('文字层 PDF', original, kind: 'pdf');
  });
  tearDown(() async {
    await store.close();
    await root.delete(recursive: true);
  });
  PdfCanonicalPage page(int ordinal, int start, String text) =>
      PdfCanonicalPage(
        ordinal: ordinal,
        start: start,
        text: text,
        width: 595.276,
        height: 841.89,
        rotation: 0,
      );

  test('PDF coordinates count real text and page endings, never page strides or scanned placeholders', () async {
    final state = await store.preparePdfIndex(id, original, 3);
    expect(state.units, 0);
    expect(state.indexed, 0);
    const text = '狐狸💡在桥边';
    final first = page(0, 0, text);
    await store.appendPdfPage(id, original, first);
    final blank = page(1, first.page.unitEnd, '');
    await store.appendPdfPage(id, original, blank);
    final last = page(2, blank.page.unitEnd, '后来，她回到了家。');
    await store.appendPdfPage(id, original, last);
    final finished = (await store.pdfIndexState(id))!;
    expect(finished.complete, true);
    expect(finished.units, '$text\n后来，她回到了家。\n'.length);
    expect(
      (await store.selection(id, 0, finished.units)).text,
      '$text\n后来，她回到了家。\n',
    );
    expect((await store.pdfPage(id, 1))!.hasText, false);
    final pages = await store.pdfPagesForRange(id, 0, finished.units);
    expect(pages.where((p) => p.hasText).map((p) => p.ordinal), [0, 2]);
    expect(
      (await store.readStatistics(id)).units,
      0,
      reason: 'Local indexing must not grant read permission',
    );
    await store.markRead(id, [SourceRange(0, first.page.unitEnd)]);
    expect(
      await store.permitsSource(
        id,
        SourceRange(last.page.start, last.page.end),
        visible: [],
        position: first.page.start,
      ),
      false,
    );
    expect((await store.pdfPage(id, 0))!.hash, pdfTextHash(text));
  });
  test('page transaction rejects stale progress and a changed source without modifying committed text', () async {
    await store.preparePdfIndex(id, original, 3);
    final first = page(0, 0, '第一页');
    await store.appendPdfPage(id, original, first);
    await expectLater(
      store.appendPdfPage(id, original, page(0, 0, '替换')),
      throwsStateError,
    );
    await expectLater(
      store.appendPdfPage(id, original, page(1, 0, '偏移错误')),
      throwsStateError,
    );
    await expectLater(store.preparePdfIndex(id, original, 4), throwsStateError);
    await store.customStatement('UPDATE books SET path=? WHERE id=?', [
      '/changed.pdf',
      id,
    ]);
    await expectLater(
      store.appendPdfPage(id, original, page(1, first.page.unitEnd, '第二页')),
      throwsStateError,
    );
    final state = (await store.pdfIndexState(id))!;
    expect(state.indexed, 1);
    expect(state.units, first.page.unitEnd);
    expect((await store.selection(id, 0, state.units)).text, '第一页\n');
  });
  test('paused text prefix reopens and continues without rewriting prior offsets or hashes', () async {
    await store.close();
    store = ReaderStore(File(p.join(root.path, 'reader.sqlite')));
    id = await store.addBook('断点 PDF', original, kind: 'pdf');
    await store.preparePdfIndex(id, original, 2);
    final first = page(0, 0, '先前的文字😀');
    await store.appendPdfPage(id, original, first);
    await store.pausePdfIndex(id);
    await store.close();
    store = ReaderStore(File(p.join(root.path, 'reader.sqlite')));
    final state = await store.preparePdfIndex(id, original, 2);
    expect(state.status, 'paused');
    expect(state.indexed, 1);
    await store.appendPdfPage(id, original, page(1, state.units, '后来的文字'));
    expect((await store.pdfPage(id, 0))!.hash, first.page.hash);
    expect((await store.pdfPage(id, 1))!.start, first.page.unitEnd);
    expect((await store.pdfIndexState(id))!.complete, true);
  });
  test('backup pauses the index snapshot and restores its binding to the new PDF source', () async {
    await store.preparePdfIndex(id, original, 8);
    await store.appendPdfPage(id, original, page(0, 0, '可供阅读的第一段'));
    final backup = LibraryBackup(store, root, root);
    final file = await backup.create(Directory(p.join(root.path, 'work')));
    final preview = await backup.inspect(file);
    expect(preview.metadata['schema'], readerSchemaVersion);
    final restored = ReaderStore(
      File(p.join(preview.directory, 'reader.sqlite')),
    );
    try {
      final book = (await restored.books()).single;
      final state = (await restored.pdfIndexState(book.id))!;
      expect(state.status, 'paused');
      expect(state.source, book.path);
      expect(p.isWithin(preview.directory, state.source), true);
      expect(
        (await restored.pdfPage(book.id, 0))!.hash,
        pdfTextHash('可供阅读的第一段'),
      );
      final resumed = await restored.preparePdfIndex(book.id, book.path, 8);
      await restored.appendPdfPage(
        book.id,
        book.path,
        page(1, resumed.units, '第二段'),
      );
      expect((await restored.pdfIndexState(book.id))!.indexed, 2);
    } finally {
      await restored.close();
    }
    expect(
      (await store.pdfIndexState(id))!.status,
      'running',
      reason: 'Snapshot must not mutate active index',
    );
  });
  test('canonical blocks bound allocations, preserve supplementary characters and reject malformed text', () {
    final value = page(0, 137, '段落😀\n' * 12000);
    final blocks = value.blocks(7);
    expect(blocks.first.start, 137);
    expect(blocks.first.ordinal, 7);
    expect(blocks.map((b) => b.text).join(), value.canonical);
    for (var i = 1; i < blocks.length; i++) {
      expect(blocks[i].start, blocks[i - 1].end);
    }
    expect(blocks.every((b) => b.text.length <= 8192), true);
    expect(
      () => page(0, 0, String.fromCharCode(0xd800)),
      throwsFormatException,
    );
    expect(() => page(0, 0, 'bad\u0000text'), throwsFormatException);
    expect(
      () => page(0, 0, 'a' * (maxPdfTextPageUnits + 1)),
      throwsFormatException,
    );
  });
}
