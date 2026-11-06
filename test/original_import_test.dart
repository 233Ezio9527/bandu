import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/data/book_import.dart';
import 'package:bandu_reader/data/library_backup.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/schema_version.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('schema25 backup refuses a missing fingerprint structure without changing text', () async {
    final parent = Directory('D:/codex-toolchains/temp/bandu');
    await parent.create(recursive: true);
    final root = await parent.createTemp('original-missing-v041-');
    final store = ReaderStore(File('${root.path}/reader.sqlite'));
    try {
      final imported = await BookImportJob(
        store,
        Directory('${root.path}/originals'),
      ).run('样本.txt', Stream.value(utf8.encode('银狐等候。')));
      expect(imported.status, BookImportStatus.imported);
      await store.customStatement('DROP TABLE original_fingerprints');
      await expectLater(
        LibraryBackup(
          store,
          root,
          root,
        ).create(Directory('${root.path}/backup')),
        throwsFormatException,
      );
      expect((await store.selection(imported.bookId!, 0, 5)).text, '银狐等候。');
    } finally {
      await store.close();
      if (!root.path
          .replaceAll('\\', '/')
          .contains('/temp/bandu/original-missing-v041-')) {
        throw StateError('Unexpected test root');
      }
      await root.delete(recursive: true);
    }
  });
  test('import retains the selected original name and encoded-byte identity through backup', () async {
    final parent = Directory('D:/codex-toolchains/temp/bandu');
    await parent.create(recursive: true);
    final root = await parent.createTemp('original-import-v041-');
    final store = ReaderStore(File('${root.path}/reader.sqlite'));
    ReaderStore? restored;
    try {
      final raw = utf8.encode('银狐在桥边等候。\r\n旅人读信。');
      final result = await BookImportJob(
        store,
        Directory('${root.path}/originals'),
      ).run('源小说.TXT', Stream.value(raw));
      expect(result.status, BookImportStatus.imported, reason: result.error);
      final book = (await store.books()).single,
          fingerprint = (await store.originalFingerprint(result.bookId!))!;
      expect(fingerprint.name, '源小说.TXT');
      expect(fingerprint.format, 'txt');
      expect(fingerprint.fingerprint.sha256, sha256.convert(raw).toString());
      expect(fingerprint.fingerprint.bytes, raw.length);
      expect(raw.length, greaterThan(book.units));
      await store.customStatement('UPDATE books SET title=? WHERE id=?', [
        '改过的显示书名',
        book.id,
      ]);
      final source = await store.selection(book.id, 0, book.units);
      await store.saveQuote(await store.selection(book.id, 0, 2));
      final service = LibraryBackup(store, root, root),
          archive = await service.create(Directory('${root.path}/backup'));
      final preview = await service.inspect(archive);
      expect(preview.metadata['schema'], readerSchemaVersion);
      restored = ReaderStore(File('${preview.directory}/reader.sqlite'));
      final copy = (await restored.originalFingerprint(book.id))!;
      expect(copy.name, fingerprint.name);
      expect(copy.fingerprint, fingerprint.fingerprint);
      expect(
        (await restored.selection(book.id, 0, book.units)).text,
        source.text,
      );
      expect((await restored.books()).single.title, '改过的显示书名');
      expect(
        (await restored.quotes(book.id)).single.text,
        (await store.quotes(book.id)).single.text,
      );
      expect((await restored.usageTotals()).attempts, 0);
    } finally {
      await restored?.close();
      await store.close();
      if (!root.path
          .replaceAll('\\', '/')
          .contains('/temp/bandu/original-import-v041-')) {
        throw StateError('Unexpected test root');
      }
      await root.delete(recursive: true);
    }
  });
  test('changed managed originals are refused during backup instead of silently replacing their identity', () async {
    final parent = Directory('D:/codex-toolchains/temp/bandu');
    await parent.create(recursive: true);
    final root = await parent.createTemp('original-change-v041-');
    final store = ReaderStore(File('${root.path}/reader.sqlite'));
    try {
      final result = await BookImportJob(
        store,
        Directory('${root.path}/originals'),
      ).run('原书.txt', Stream.value(utf8.encode('银狐等候。')));
      expect(result.status, BookImportStatus.imported);
      final book = (await store.books()).single,
          before = (await store.originalFingerprint(result.bookId!))!;
      await File(book.path).writeAsString('外部改动了原文件。');
      final service = LibraryBackup(store, root, root);
      await expectLater(
        service.create(Directory('${root.path}/changed-backup')),
        throwsFormatException,
      );
      expect(
        (await store.originalFingerprint(book.id))!.fingerprint,
        before.fingerprint,
      );
      expect((await store.selection(book.id, 0, book.units)).text, '银狐等候。');
      expect((await store.usageTotals()).attempts, 0);
    } finally {
      await store.close();
      if (!root.path
          .replaceAll('\\', '/')
          .contains('/temp/bandu/original-change-v041-')) {
        throw StateError('Unexpected test root');
      }
      await root.delete(recursive: true);
    }
  });
}
