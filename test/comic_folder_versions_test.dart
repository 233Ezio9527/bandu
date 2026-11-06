import 'dart:io';

import 'package:bandu_reader/core/source_fingerprint.dart';
import 'package:bandu_reader/data/book_import.dart';
import 'package:bandu_reader/data/comic_folder_import.dart';
import 'package:bandu_reader/data/comic_options.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/shelf_repository.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Directory root, originals, selected;
  late ReaderStore store;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('bandu-folder-versions-');
    originals = await Directory('${root.path}/originals').create();
    selected = await Directory('${root.path}/selected').create();
    await File('test/fixtures/comics/page1.png').copy('${selected.path}/1.png');
    store = ReaderStore.forTest(NativeDatabase.memory());
  });
  tearDown(() async {
    await store.close();
    await root.delete(recursive: true);
  });
  Future<BookImportResult> first() => ComicFolderImportJob(
    store,
    originals,
  ).run('漫画.v1', directory: selected.path);
  Future<void> change() =>
      File('test/fixtures/comics/page2.png')
          .copy('${selected.path}/2.png')
          .then((_) {});
  Future<Set<String>> files() async =>
      (await originals.list().toList()).map((f) => f.path).toSet();
  Future<String> path(int id) async =>
      (await ShelfRepository(store, root).byId(id))!.book.path;

  test(
    'same folder produces identical bytes, opens existing and retains position',
    () async {
      final one = await first(), id = one.bookId!;
      await ShelfRepository(
        store,
        root,
      ).saveComicPosition(id, const ComicPosition(0, fraction: .4));
      final known = (await store.originalFingerprint(id))!;
      expect(known.name, '漫画.v1.cbz');
      expect(known.format, 'comic');
      final before = await files();
      final two = await first();
      expect(two.status, BookImportStatus.existing, reason: two.error);
      expect(two.bookId, id);
      expect(await files(), before);
      expect(
        (await ShelfRepository(store, root).comicPosition(id, 1)).fraction,
        .4,
      );
      expect(
        await fingerprintLocalFile(File(await path(id))),
        known.fingerprint,
      );
      expect((await store.usageTotals()).attempts, 0);
    },
  );

  test('changed folder publishes new source, preserves old bytes and resets position', () async {
    final one = await first(), old = one.bookId!;
    final previous = (await store.originalFingerprint(old))!;
    await ShelfRepository(
      store,
      root,
    ).saveComicPosition(old, const ComicPosition(0, fraction: .4));
    await change();
    final verified = <bool>[];
    var pauses = 0;
    final two = await ComicFolderImportJob(store, originals).run(
      '漫画.v1',
      directory: selected.path,
      chooseSourceVersion: (candidates) async {
        expect(candidates.map((c) => c.book.id), [old]);
        return SourceImportDecision.update(old);
      },
      beforeSourceUpdate: (id) async {
        expect(id, old);
        pauses++;
      },
      onSourceVerification: (p) => verified.add(p.incoming),
    );
    expect(two.status, BookImportStatus.imported, reason: two.error);
    expect(two.previousBookId, old);
    expect(two.versionRevision, 2);
    expect(pauses, 1);
    expect(verified, containsAll([true, false]));
    expect((await store.bookVersion(old)).currentBookId, two.bookId);
    expect((await store.comicPages(old, start: 0)), hasLength(1));
    expect((await store.comicPages(two.bookId!, start: 0)), hasLength(2));
    expect(
      (await ShelfRepository(
        store,
        root,
      ).comicPosition(two.bookId!, 2)).fraction,
      0,
    );
    expect(
      await fingerprintLocalFile(File(await path(old))),
      previous.fingerprint,
    );
    expect(await files(), hasLength(2));
    expect((await selected.list().toList()), hasLength(2));
    expect((await store.usageTotals()).attempts, 0);
  });

  test(
    'explicit identical update creates no version and pauses no work',
    () async {
      final old = (await first()).bookId!;
      final result = await ComicFolderImportJob(store, originals).run(
        '漫画.v1',
        directory: selected.path,
        updateBookId: old,
        beforeSourceUpdate: (_) async =>
            fail('Unchanged source must not pause'),
      );
      expect(result.status, BookImportStatus.existing, reason: result.error);
      expect(await store.bookVersionPage(old), hasLength(1));
      expect(await files(), hasLength(1));
    },
  );

  for (final cancel in [false, true]) {
    test(
      'source choice ${cancel ? 'cancel' : 'separate'} preserves original',
      () async {
        final old = (await first()).bookId!;
        await change();
        final before = await files();
        final result = await ComicFolderImportJob(store, originals).run(
          '漫画.v1',
          directory: selected.path,
          chooseSourceVersion: (_) async =>
              cancel ? null : const SourceImportDecision.separate(),
        );
        expect(
          result.status,
          cancel ? BookImportStatus.skipped : BookImportStatus.imported,
        );
        expect(result.updated, false);
        expect((await store.bookVersion(old)).isCurrent, true);
        if (cancel) {
          expect(await files(), before);
        } else {
          expect(
            (await store.bookVersion(result.bookId!)).familyId,
            isNot((await store.bookVersion(old)).familyId),
          );
        }
      },
    );
  }

  for (final choice in <bool?>[null, false]) {
    test(
      'trashed duplicate choice $choice does not silently restore or update',
      () async {
        final old = (await first()).bookId!;
        await ShelfRepository(store, root).trash(old, true);
        final result = await ComicFolderImportJob(store, originals).run(
          '漫画.v1',
          directory: selected.path,
          chooseDuplicate: (d) async {
            expect(d.trashed, true);
            return choice;
          },
          chooseSourceVersion: (_) async =>
              fail('Explicit duplicate choice already decided'),
        );
        expect(
          result.status,
          choice == null ? BookImportStatus.skipped : BookImportStatus.imported,
        );
        expect((await ShelfRepository(store, root).byId(old))!.trashed, true);
        expect(await files(), hasLength(choice == null ? 1 : 2));
      },
    );
  }

  test('cancel after decision preserves old current head and cleans owned snapshot', () async {
    final old = (await first()).bookId!;
    await change();
    final before = await files(), job = ComicFolderImportJob(store, originals);
    final result = await job.run(
      '漫画.v1',
      directory: selected.path,
      chooseSourceVersion: (_) async {
        job.cancel();
        return SourceImportDecision.update(old);
      },
    );
    expect(result.status, BookImportStatus.paused);
    expect(result.bookId, isNull);
    expect(await files(), before);
    expect((await store.bookVersion(old)).currentBookId, old);
  });

  test('tampered old archive is rejected before pausing and keeps old index intact', () async {
    final old = (await first()).bookId!;
    await File(await path(old)).writeAsString('changed externally');
    await change();
    final result = await ComicFolderImportJob(store, originals).run(
      '漫画.v1',
      directory: selected.path,
      updateBookId: old,
      beforeSourceUpdate: (_) async => fail('Invalid original must not pause'),
    );
    expect(result.status, BookImportStatus.failed);
    expect(result.bookId, null);
    expect((await store.bookVersion(old)).currentBookId, old);
    expect(await store.comicPages(old, start: 0), hasLength(1));
    expect(await files(), hasLength(1));
  });

  test(
    'platform pack shares identity and callbacks without a second archive copy',
    () async {
      Future<void> pack(String path, dynamic _) async {
        await File('test/fixtures/comics/natural.cbz').copy(path);
      }

      final first = await ComicFolderImportJob(
        store,
        originals,
      ).run('安卓', pack: pack);
      final second = await ComicFolderImportJob(
        store,
        originals,
      ).run('安卓', pack: pack);
      expect(first.status, BookImportStatus.imported, reason: first.error);
      expect(second.status, BookImportStatus.existing, reason: second.error);
      expect(second.bookId, first.bookId);
      expect(await files(), hasLength(1));
      expect((await store.originalFingerprint(first.bookId!))!.name, '安卓.cbz');
    },
  );
}
