import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/data/book_import.dart';
import 'package:bandu_reader/data/library_backup.dart';
import 'package:bandu_reader/data/migration_snapshot.dart';
import 'package:bandu_reader/data/original_identity.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/schema_version.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart' as sql;

import 'helpers/legacy_schema.dart';

void main() {
  test('schema24 upgrade snapshots the old library and fills only raw-file metadata', () async {
    final parent = Directory('D:/codex-toolchains/temp/bandu');
    await parent.create(recursive: true);
    final root = await parent.createTemp('original-upgrade-v041-'),
        originals = Directory('${root.path}/originals');
    final path = '${root.path}/reader.sqlite';
    ReaderStore? opened;
    try {
      final raw = utf8.encode('银狐等待旅人。\n'), seed = ReaderStore(File(path));
      final imported = await BookImportJob(
        seed,
        originals,
      ).run('旧原书.txt', Stream.value(raw));
      expect(imported.status, BookImportStatus.imported);
      final id = imported.bookId!, original = (await seed.books()).single.path;
      await seed.saveQuote(await seed.selection(id, 0, 2));
      await seed.saveReadingState(
        id,
        const ReadingState(offset: 3, fontSize: 22),
      );
      await seed.close();
      final old = sql.sqlite3.open(path);
      try {
        removeFutureFixtureTables(old, 24);
        old.execute('PRAGMA user_version=24');
      } finally {
        old.close();
      }
      final snapshot = await snapshotBeforeUpgrade(path);
      expect(snapshot, isNotNull);
      final before = sql.sqlite3.open(snapshot!, mode: sql.OpenMode.readOnly);
      try {
        expect(before.select('PRAGMA user_version').single.values.single, 24);
        expect(
          before.select(
            "SELECT name FROM sqlite_master WHERE name='original_fingerprints'",
          ),
          isEmpty,
        );
        expect(
          before.select('SELECT start,end,body FROM quotes').single.values,
          [0, 2, '银狐'],
        );
      } finally {
        before.close();
      }
      opened = ReaderStore(File(path));
      expect(opened.schemaVersion, readerSchemaVersion);
      expect(await opened.originalFingerprint(id), isNull);
      final missing = await OriginalIdentity(opened, originals).fillLegacy();
      expect(missing, 0);
      final record = (await opened.originalFingerprint(id))!;
      expect(record.name, isEmpty);
      expect(record.fingerprint.sha256, sha256.convert(raw).toString());
      expect(record.fingerprint.bytes, raw.length);
      expect((await opened.readingState(id)).offset, 3);
      expect((await opened.quotes(id)).single.text, '银狐');
      expect((await opened.usageTotals()).attempts, 0);
      expect(await File(original).readAsBytes(), raw);
      final service = LibraryBackup(opened, root, root),
          archive = await service.create(Directory('${root.path}/backup'));
      expect(
        (await service.inspect(archive)).metadata['schema'],
        readerSchemaVersion,
      );
      expect(await snapshotBeforeUpgrade(path), isNull);
    } finally {
      await opened?.close();
      if (!root.path
          .replaceAll('\\', '/')
          .contains('/temp/bandu/original-upgrade-v041-')) {
        throw StateError('Unexpected test root');
      }
      await root.delete(recursive: true);
    }
  });
}
