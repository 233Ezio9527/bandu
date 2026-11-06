import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/data/book_import.dart';
import 'package:bandu_reader/data/original_identity.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:flutter_test/flutter_test.dart';

import 'duplicate_original_test.dart' show fixture;

void main() {
  test(
    'known verified duplicate does not scan unrelated missing legacy originals',
    () => fixture((root, originals, store) async {
      final raw = utf8.encode('已有原文。');
      final known = await BookImportJob(
        store,
        originals,
      ).run('已有.txt', Stream.value(raw));
      final other = await BookImportJob(
        store,
        originals,
      ).run('旧书.txt', Stream.value(utf8.encode('另一份旧书正文。')));
      final legacy = (await store.books()).firstWhere(
        (b) => b.id == other.bookId,
      );
      await store.customStatement(
        'DELETE FROM original_fingerprints WHERE book_id=?',
        [legacy.id],
      );
      await File(legacy.path).delete();
      await store.saveReadingState(
        known.bookId!,
        const ReadingState(offset: 2),
      );
      var scanned = false;
      final result = await BookImportJob(store, originals).run(
        '重复.txt',
        Stream.value(raw),
        reuseExisting: true,
        onIdentityProgress: (_) => scanned = true,
      );
      expect(result.status, BookImportStatus.existing);
      expect(result.bookId, known.bookId);
      expect(result.notice, isEmpty);
      expect(scanned, false);
      expect(await store.originalFingerprint(legacy.id), isNull);
      expect((await store.readingState(known.bookId!)).offset, 2);
      expect((await store.usageTotals()).attempts, 0);
    }),
  );
  test(
    'different byte size never hashes or binds an unrelated old source',
    () => fixture((root, originals, store) async {
      final first = await BookImportJob(
        store,
        originals,
      ).run('旧书.txt', Stream.value(utf8.encode('这是一份更长的旧书正文。')));
      await store.customStatement('DELETE FROM original_fingerprints');
      var bytesSeen = 0;
      final result = await BookImportJob(store, originals).run(
        '新书.txt',
        Stream.value(utf8.encode('新文。')),
        reuseExisting: true,
        onIdentityProgress: (value) {
          if (value.bytesRead > bytesSeen) bytesSeen = value.bytesRead;
        },
      );
      expect(result.status, BookImportStatus.imported);
      expect(result.notice, isEmpty);
      expect(bytesSeen, 0);
      expect(await store.originalFingerprint(first.bookId!), isNull);
    }),
  );
  test(
    'same-size different hash does not decode or validate unrelated canonical text',
    () => fixture((root, originals, store) async {
      final first = await BookImportJob(
        store,
        originals,
      ).run('旧书.txt', Stream.value(utf8.encode('旧文甲。')));
      await store.customStatement('DELETE FROM original_fingerprints');
      // Inconsistent canonical body would fail a full check. It is irrelevant to
      // this incoming byte hash and must not be associated with the raw file.
      await store.customStatement('UPDATE blocks SET body=? WHERE book_id=?', [
        '旧文乙。',
        first.bookId!,
      ]);
      final result = await BookImportJob(
        store,
        originals,
      ).run('新书.txt', Stream.value(utf8.encode('新文甲。')), reuseExisting: true);
      expect(result.status, BookImportStatus.imported);
      expect(result.notice, isEmpty);
      expect(await store.originalFingerprint(first.bookId!), isNull);
      expect(await OriginalIdentity(store, originals).fillLegacy(), 1);
      expect(await store.originalFingerprint(first.bookId!), isNull);
    }),
  );
  test(
    'matching bytes still require canonical validation before reusing a legacy book',
    () => fixture((root, originals, store) async {
      final raw = utf8.encode('旧文甲。');
      final first = await BookImportJob(
        store,
        originals,
      ).run('旧书.txt', Stream.value(raw));
      await store.customStatement('DELETE FROM original_fingerprints');
      await store.customStatement('UPDATE blocks SET body=? WHERE book_id=?', [
        '旧文乙。',
        first.bookId!,
      ]);
      final result = await BookImportJob(
        store,
        originals,
      ).run('新书.txt', Stream.value(raw), reuseExisting: true);
      expect(result.status, BookImportStatus.imported);
      expect(result.bookId, isNot(first.bookId));
      expect(result.notice, contains('1 本旧书'));
      expect(await store.originalFingerprint(first.bookId!), isNull);
    }),
  );
  test(
    'same bytes in an old Markdown file are not a TXT candidate',
    () => fixture((root, originals, store) async {
      final raw = utf8.encode('同一正文。');
      final md = await BookImportJob(
        store,
        originals,
      ).run('旧书.md', Stream.value(raw));
      await store.customStatement('DELETE FROM original_fingerprints');
      var hashed = false;
      final result = await BookImportJob(store, originals).run(
        '新书.txt',
        Stream.value(raw),
        reuseExisting: true,
        onIdentityProgress: (value) {
          if (value.bytesRead > 0) hashed = true;
        },
      );
      expect(result.status, BookImportStatus.imported);
      expect(result.notice, isEmpty);
      expect(hashed, false);
      expect(await store.originalFingerprint(md.bookId!), isNull);
    }),
  );
  test(
    'explicit full legacy backfill remains available for all valid old sources',
    () => fixture((root, originals, store) async {
      final first = await BookImportJob(
        store,
        originals,
      ).run('旧一.txt', Stream.value(utf8.encode('旧一正文。')));
      final second = await BookImportJob(
        store,
        originals,
      ).run('旧二.txt', Stream.value(utf8.encode('旧二正文较长。')));
      await store.customStatement('DELETE FROM original_fingerprints');
      final incoming = await BookImportJob(
        store,
        originals,
      ).run('新书.txt', Stream.value(utf8.encode('新。')), reuseExisting: true);
      expect(incoming.status, BookImportStatus.imported);
      expect(await store.originalFingerprint(first.bookId!), isNull);
      expect(await store.originalFingerprint(second.bookId!), isNull);
      expect(await OriginalIdentity(store, originals).fillLegacy(), 0);
      expect(await store.originalFingerprint(first.bookId!), isNotNull);
      expect(await store.originalFingerprint(second.bookId!), isNotNull);
    }),
  );
  test(
    'candidate format and fingerprint are paired rather than silently scanning everything',
    () => fixture((root, originals, store) async {
      await expectLater(
        OriginalIdentity(store, originals).fillLegacy(matchingFormat: 'txt'),
        throwsArgumentError,
      );
    }),
  );
}
