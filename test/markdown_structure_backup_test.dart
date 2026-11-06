@Timeout(Duration(minutes: 2))
library;

import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/core/source_fingerprint.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/library_backup.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/selective_restore.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/foundation.dart' show debugPrint;

void main() {
  test('v3 Markdown display metadata restores with identical canonical text, marks and progress', () async {
    final parent = await Directory('D:/codex-toolchains/temp/bandu')
        .create(recursive: true);
    final root = await parent.createTemp('markdown-structure-v058-');
    // Preserve this owned fixture/evidence directory; no cleanup command or
    // test teardown deletes files in this scenario.
    final source = File('${root.path}/originals/source.md');
    await source.parent.create(recursive: true);
    const text = '> 引用\n\n- 列表\n\n| 角色 | 来源 |\n| --- | --- |\n| 银狐🦊 | 河岸 |\n';
    final bytes = utf8.encode(text);
    await source.writeAsBytes(bytes);
    final store = ReaderStore(File('${root.path}/reader.sqlite'));
    try {
      final id = await store.addBook('可移植表格', source.path);
      await store.addBlocks(id, [const TextBlock(0, 0, text)]);
      await store.setState(id, 'ready');
      await store.saveOriginalFingerprint(
        id,
        '原始名称.md',
        'md',
        SourceFingerprint('${sha256.convert(bytes)}', bytes.length),
      );
      await store.ensureMarkdownPresentation((await store.books()).single);
      final start = text.indexOf('银狐');
      await store.saveQuote(await store.selection(id, start, start + 4));
      await store.saveReadingState(
        id,
        ReadingState(offset: start, fontSize: 23),
      );
      final before = await store.window(id, 0);
      final backup = LibraryBackup(store, root, root);
      final archive = await backup.create(Directory('${root.path}/backup'));
      final preview = await backup.inspect(archive);
      final restored = ReaderStore(File('${preview.directory}/reader.sqlite'));
      try {
        final after = await restored.window(id, 0);
        expect(after.text, text);
        expect(
          after.markdownBlocks.map((b) => b.toRow()),
          before.markdownBlocks.map((b) => b.toRow()),
        );
        expect((await restored.quotes(id)).single.text, '银狐🦊');
        expect((await restored.quotes(id)).single.start, start);
        expect((await restored.readingState(id)).offset, start);
        expect((await restored.readingState(id)).fontSize, 23);
        expect((await restored.originalFingerprint(id))!.name, '原始名称.md');
        expect((await restored.usageTotals()).attempts, 0);
      } finally {
        await restored.close();
      }
      final service = SelectiveRestore(store, root, root);
      final catalog = await service.catalog(preview);
      final review = await service.review(preview, [
        RestoreDecision(
          familyId: catalog.incoming.single.id,
          action: RestoreAction.copy,
        ),
      ]);
      expect(review.blockers, isEmpty);
      final merged = await service.prepare(preview, review);
      final copied = ReaderStore(File('${merged.directory}/reader.sqlite'));
      try {
        final copy = (await copied.books()).singleWhere(
          (book) => book.id != id,
        );
        final after = await copied.window(copy.id, 0);
        expect(after.text, text);
        expect(
          after.markdownBlocks.map((b) => b.toRow()),
          before.markdownBlocks.map((b) => b.toRow()),
        );
        final mark = (await copied.quotes(copy.id)).single;
        expect(mark.bookId, copy.id);
        expect(mark.start, start);
        expect(mark.text, '银狐🦊');
        expect((await copied.readingState(copy.id)).offset, start);
        expect(
          await copied
              .customSelect(
                "SELECT name FROM sqlite_master WHERE name='markdown_blocks_pending'",
              )
              .get(),
          isEmpty,
        );
        expect((await copied.usageTotals()).attempts, 0);
      } finally {
        await copied.close();
      }
      expect(
        '${sha256.convert(await source.readAsBytes())}',
        '${sha256.convert(bytes)}',
      );
    } finally {
      await store.close();
    }
    // Kept for independent inspection if needed.
    debugPrint('Preserved Markdown v3 backup fixture: ${root.path}');
  });
}
