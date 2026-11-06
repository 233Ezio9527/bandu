import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/data/book_import.dart';
import 'package:bandu_reader/data/original_identity.dart';
import 'package:bandu_reader/core/text_encoding.dart';
import 'package:enough_convert/gbk.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/shelf_repository.dart';
import 'package:flutter_test/flutter_test.dart';

Future<void> fixture(
  Future<void> Function(Directory root, Directory originals, ReaderStore store)
  run,
) async {
  final parent = Directory('D:/codex-toolchains/temp/bandu');
  await parent.create(recursive: true);
  final root = await parent.createTemp('duplicate-original-v041-'),
      originals = Directory('${root.path}/originals');
  final store = ReaderStore(File('${root.path}/reader.sqlite'));
  try {
    await run(root, originals, store);
  } finally {
    await store.close();
    if (!root.path
        .replaceAll('\\', '/')
        .contains('/temp/bandu/duplicate-original-v041-')) {
      throw StateError('Unexpected test root');
    }
    await root.delete(recursive: true);
  }
}

void main() {
  test(
    'exact repeated bytes under a different filename reuse progress, quotes and the original file',
    () => fixture((root, originals, store) async {
      final raw = utf8.encode('银狐等候旅人。');
      final first = await BookImportJob(
        store,
        originals,
      ).run('原书.txt', Stream.value(raw));
      expect(first.status, BookImportStatus.imported);
      final book = first.bookId!;
      await store.saveQuote(await store.selection(book, 0, 2));
      await store.saveReadingState(
        book,
        const ReadingState(offset: 3, fontSize: 22),
      );
      var encodingAsked = false;
      final duplicate = await BookImportJob(store, originals).run(
        '改名.txt',
        Stream.value(raw),
        reuseExisting: true,
        chooseEncoding: (_, _) async {
          encodingAsked = true;
          return null;
        },
      );
      expect(duplicate.status, BookImportStatus.existing);
      expect(duplicate.bookId, book);
      expect(encodingAsked, false);
      expect(duplicate.notice, isEmpty);
      expect((await store.books()).length, 1);
      expect(
        (await originals.list().where((e) => e is File).toList()).length,
        1,
      );
      expect((await store.readingState(book)).offset, 3);
      expect((await store.quotes(book)).single.text, '银狐');
      expect((await store.originalFingerprint(book))!.name, '原书.txt');
      expect((await store.usageTotals()).attempts, 0);
    }),
  );
  test(
    'legacy originals receive byte fingerprints without inventing their old selected filename',
    () => fixture((root, originals, store) async {
      final raw = utf8.encode('旧书正文。');
      final first = await BookImportJob(
        store,
        originals,
      ).run('旧书.txt', Stream.value(raw));
      await store.customStatement('DELETE FROM original_fingerprints');
      var progressSeen = false;
      final duplicate = await BookImportJob(store, originals).run(
        '另一名字.txt',
        Stream.value(raw),
        reuseExisting: true,
        onIdentityProgress: (p) {
          progressSeen = true;
          expect(p.total, 1);
        },
      );
      expect(duplicate.status, BookImportStatus.existing);
      expect(duplicate.bookId, first.bookId);
      expect(progressSeen, true);
      expect((await store.originalFingerprint(first.bookId!))!.name, isEmpty);
      expect((await store.usageTotals()).attempts, 0);
    }),
  );
  test(
    'legacy changed original cannot inherit a different saved body',
    () => fixture((root, originals, store) async {
      final old = await BookImportJob(
        store,
        originals,
      ).run('旧书.txt', Stream.value(utf8.encode('原始正文。')));
      final book = (await store.books()).single;
      await store.customStatement('DELETE FROM original_fingerprints');
      await File(book.path).writeAsString('替换正文。');
      final result = await BookImportJob(
        store,
        originals,
      ).run('新文件.txt', Stream.value(utf8.encode('替换正文。')), reuseExisting: true);
      expect(result.status, BookImportStatus.imported);
      expect(result.bookId, isNot(old.bookId));
      expect(result.notice, contains('1 本旧书'));
      expect(await store.originalFingerprint(book.id), isNull);
      expect((await store.selection(book.id, 0, book.units)).text, '原始正文。');
      expect((await store.books()).length, 2);
    }),
  );
  test(
    'legacy canonical comparison preserves BOM, CRLF, supplementary decoding',
    () => fixture((root, originals, store) async {
      final text = '\uFEFF银狐🤓\r\n河岸。';
      final raw = utf8.encode(text);
      final first = await BookImportJob(
        store,
        originals,
      ).run('原书.txt', Stream.value(raw));
      await store.customStatement('DELETE FROM original_fingerprints');
      final duplicate = await BookImportJob(
        store,
        originals,
      ).run('重导.txt', Stream.value(raw), reuseExisting: true);
      expect(duplicate.status, BookImportStatus.existing);
      expect(duplicate.bookId, first.bookId);
      expect(
        (await store.selection(first.bookId!, 0, text.length - 1)).text,
        text.substring(1),
      );
    }),
  );
  for (final encoding in [
    TextEncoding.gbk,
    TextEncoding.utf16le,
    TextEncoding.utf16be,
  ]) {
    test(
      'legacy canonical comparison uses saved ${encoding.name} across bounded chunks',
      () => fixture((root, originals, store) async {
        final text = '银狐等待旅人。\r\n' * 8000;
        final raw = encoding == TextEncoding.gbk
            ? const GbkEncoder().convert(text)
            : [
                for (final unit in text.codeUnits)
                  ...(encoding == TextEncoding.utf16le
                      ? [unit & 255, unit >> 8]
                      : [unit >> 8, unit & 255]),
              ];
        final first = await BookImportJob(store, originals).run(
          '编码.txt',
          Stream.value(raw),
          chooseEncoding: (_, _) async => encoding,
        );
        expect(first.status, BookImportStatus.imported, reason: first.error);
        await store.customStatement('DELETE FROM original_fingerprints');
        final result = await BookImportJob(
          store,
          originals,
        ).run('重导.txt', Stream.value(raw), reuseExisting: true);
        expect(result.status, BookImportStatus.existing, reason: result.error);
        expect(result.bookId, first.bookId);
        expect(result.notice, isEmpty);
      }),
    );
  }
  test(
    'unverifiable legacy PDF layout is not bound to a current byte hash',
    () => fixture((root, originals, store) async {
      await originals.create(recursive: true);
      final file = File('${originals.path}/legacy.pdf');
      await file.writeAsString('%PDF synthetic source');
      final id = await store.addBook('旧 PDF', file.path, kind: 'pdf');
      await store.setState(id, 'ready');
      expect(await OriginalIdentity(store, originals).fillLegacy(), 1);
      expect(await store.originalFingerprint(id), isNull);
    }),
  );
  test(
    'a stale fingerprint never opens an externally changed managed original',
    () => fixture((root, originals, store) async {
      final raw = utf8.encode('旧版原文。');
      final first = await BookImportJob(
        store,
        originals,
      ).run('旧版.txt', Stream.value(raw));
      final old = (await store.books()).single,
          identity = (await store.originalFingerprint(first.bookId!))!;
      await File(old.path).writeAsString('外部变化。');
      final copy = await BookImportJob(
        store,
        originals,
      ).run('重导.txt', Stream.value(raw), reuseExisting: true);
      expect(copy.status, BookImportStatus.imported);
      expect(copy.bookId, isNot(first.bookId));
      expect(
        (await store.originalFingerprint(old.id))!.fingerprint,
        identity.fingerprint,
      );
      expect((await store.selection(old.id, 0, old.units)).text, '旧版原文。');
      expect((await store.books()).length, 2);
    }),
  );
  test(
    'identical Markdown and TXT bytes retain their distinct reading formats',
    () => fixture((root, originals, store) async {
      final raw = utf8.encode('# 河岸\n\n银狐**等候**。');
      final txt = await BookImportJob(
        store,
        originals,
      ).run('原文.txt', Stream.value(raw));
      final md = await BookImportJob(
        store,
        originals,
      ).run('原文.md', Stream.value(raw), reuseExisting: true);
      expect(md.status, BookImportStatus.imported);
      expect(md.bookId, isNot(txt.bookId));
      expect((await store.originalFingerprint(md.bookId!))!.format, 'md');
      expect((await store.originalFingerprint(txt.bookId!))!.format, 'txt');
      expect((await store.window(md.bookId!, 0)).markdownResources, isNotNull);
    }),
  );
  test(
    'recycled duplicates allow cancel or an explicit copy and then prefer the active copy',
    () => fixture((root, originals, store) async {
      final raw = utf8.encode('回收站原文。');
      final first = await BookImportJob(
        store,
        originals,
      ).run('回收书.txt', Stream.value(raw));
      final shelf = ShelfRepository(store, root);
      await shelf.trash(first.bookId!, true);
      final cancel = await BookImportJob(store, originals).run(
        '再次.txt',
        Stream.value(raw),
        reuseExisting: true,
        chooseDuplicate: (c) async {
          expect(c.trashed, true);
          return null;
        },
      );
      expect(cancel.status, BookImportStatus.skipped);
      final copy = await BookImportJob(store, originals).run(
        '副本.txt',
        Stream.value(raw),
        reuseExisting: true,
        chooseDuplicate: (c) async {
          expect(c.trashed, true);
          return false;
        },
      );
      expect(copy.status, BookImportStatus.imported);
      expect(copy.bookId, isNot(first.bookId));
      final active = await BookImportJob(store, originals).run(
        '第三次.txt',
        Stream.value(raw),
        reuseExisting: true,
        chooseDuplicate: (c) async {
          expect(c.trashed, false);
          return true;
        },
      );
      expect(active.status, BookImportStatus.existing);
      expect(active.bookId, copy.bookId);
      expect((await shelf.byId(first.bookId!))!.trashed, true);
    }),
  );
  test(
    'legacy fingerprint cancellation leaves no staged file or partial identity',
    () => fixture((root, originals, store) async {
      final raw = utf8.encode('银狐等候。' * 20000);
      final first = await BookImportJob(
        store,
        originals,
      ).run('大旧书.txt', Stream.value(raw));
      await store.customStatement('DELETE FROM original_fingerprints');
      final job = BookImportJob(store, originals);
      final result = await job.run(
        '取消检查.txt',
        Stream.value(raw),
        reuseExisting: true,
        onIdentityProgress: (p) {
          if (p.bytesRead > 0) job.cancel();
        },
      );
      expect(result.status, BookImportStatus.paused);
      expect(result.bookId, isNull);
      expect(await store.originalFingerprint(first.bookId!), isNull);
      expect((await store.books()).length, 1);
      expect(
        (await originals.list().where((e) => e is File).toList()).length,
        1,
      );
      expect((await store.usageTotals()).attempts, 0);
    }),
  );
  test(
    'an indexed file outside managed originals cannot be reused',
    () => fixture((root, originals, store) async {
      final raw = utf8.encode('界限测试。');
      final first = await BookImportJob(
        store,
        originals,
      ).run('原书.txt', Stream.value(raw));
      final old = (await store.books()).single;
      final outside = File('${root.path}/outside.txt');
      await outside.writeAsBytes(raw);
      await store.customStatement('UPDATE books SET path=? WHERE id=?', [
        outside.path,
        old.id,
      ]);
      final result = await BookImportJob(
        store,
        originals,
      ).run('新书.txt', Stream.value(raw), reuseExisting: true);
      expect(result.status, BookImportStatus.imported);
      expect(result.bookId, isNot(first.bookId));
      expect(await outside.readAsBytes(), raw);
    }),
  );
}
