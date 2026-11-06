import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/core/ingest_worker.dart';
import 'package:bandu_reader/core/source_fingerprint.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/shelf_repository.dart';
import 'package:bandu_reader/data/source_versions.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Directory root, originals;
  late ReaderStore store;
  late SourceVersions versions;
  var sequence = 0;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('bandu-source-publish-');
    originals = await Directory('${root.path}/originals').create();
    store = ReaderStore(File('${root.path}/reader.sqlite'));
    versions = SourceVersions(store, originals);
  });
  tearDown(() async {
    await store.close();
    await root.delete(recursive: true);
  });
  SourceFingerprint fingerprint(String text) {
    final bytes = utf8.encode(text);
    return SourceFingerprint(sha256.convert(bytes).toString(), bytes.length);
  }

  Future<int> book(
    String text, {
    String title = '书名',
    bool verified = true,
    bool managed = true,
  }) async {
    final file = File(
      '${managed ? originals.path : root.path}/source-${sequence++}.txt',
    );
    await file.writeAsString(text);
    final id = await store.addBook(title, file.path);
    await store.addBlocks(id, [TextBlock(0, 0, text)]);
    await store.setState(id, 'ready');
    if (verified) {
      await store.saveOriginalFingerprint(
        id,
        '书名.txt',
        'txt',
        fingerprint(text),
      );
    }
    return id;
  }

  Future<String> path(int id) async =>
      (await ShelfRepository(store, root).byId(id))!.book.path;

  test('candidate discovery uses original names, excludes exact copies, trash and older versions', () async {
    final old = await book('旧原文', title: '改过的显示名');
    final exact = await book('传入文件'), trash = await book('回收站版本');
    await ShelfRepository(store, root).trash(trash, true);
    final legacy = await book('旧索引', verified: false);
    final found = await versions.candidates('书名.txt', fingerprint('传入文件'));
    expect(found.map((c) => c.book.id).toSet(), {old, legacy});
    expect(found.firstWhere((c) => c.book.id == legacy).verifiable, false);
    expect(found.any((c) => c.book.id == exact), false);
    await versions.publish(await versions.prepare(old), exact);
    final after = await versions.candidates('书名.txt', fingerprint('第四版'));
    expect(after.any((c) => c.book.id == old), false);
    expect(after.any((c) => c.book.id == exact), true);
  });

  test('managed publication checks both raw files and preserves old canonical content', () async {
    final old = await book('银狐等待。'), next = await book('序言。银狐等待。');
    final target = await versions.prepare(old);
    final observed = <SourceVerificationProgress>[];
    final result = await versions.publish(
      target,
      next,
      onProgress: observed.add,
    );
    expect(result.currentBookId, next);
    expect(observed.any((p) => p.incoming), true);
    expect(observed.any((p) => !p.incoming), true);
    expect(observed.every((p) => p.bytes <= p.total), true);
    expect(await File(await path(old)).readAsString(), '银狐等待。');
    expect((await store.selection(old, 0, 5)).text, '银狐等待。');
    expect((await store.readStatistics(next)).units, 0);
    expect((await store.usageTotals()).attempts, 0);
  });

  test('changed incoming file or changed old file refuses publication without rewriting saved indexes', () async {
    final old = await book('旧版本'), next = await book('新版本');
    final target = await versions.prepare(old);
    await File(await path(next)).writeAsString('输入文件被改动');
    await expectLater(versions.publish(target, next), throwsStateError);
    expect((await store.bookVersion(old)).isCurrent, true);
    await File(await path(next)).writeAsString('新版本');
    await File(await path(old)).writeAsString('旧文件被改动');
    await expectLater(versions.publish(target, next), throwsStateError);
    expect((await store.selection(old, 0, 3)).text, '旧版本');
    expect((await store.selection(next, 0, 3)).text, '新版本');
    expect((await store.bookVersion(next)).revision, 1);
  });

  test('cancellation, unmanaged files and unverified legacy sources cannot publish updates', () async {
    final old = await book('旧版本'), next = await book('新版本');
    final outside = await book('在原书目录之外', managed: false);
    final legacy = await book('尚未核验', verified: false);
    await expectLater(versions.prepare(outside), throwsStateError);
    await expectLater(versions.prepare(legacy), throwsStateError);
    final target = await versions.prepare(old);
    var cancelled = false;
    await expectLater(
      versions.publish(
        target,
        next,
        cancelled: () => cancelled,
        onProgress: (_) {
          cancelled = true;
        },
      ),
      throwsA(isA<ImportCancelled>()),
    );
    expect((await store.bookVersion(old)).isCurrent, true);
    expect((await store.bookVersion(next)).revision, 1);
  });

  test(
    'a shared retained cover survives clearing the older source cover',
    () async {
      final old = await book('旧版本'), next = await book('新版本');
      final covers = await Directory('${root.path}/covers').create();
      final cover = File('${covers.path}/$old-1.png');
      await cover.writeAsBytes(
        await File('test/fixtures/epub-image-only/green.png').readAsBytes(),
      );
      final shelf = ShelfRepository(store, root);
      await shelf.cover(old, '$old-1.png');
      await versions.publish(await versions.prepare(old), next);
      expect((await shelf.byId(next))!.cover, '$old-1.png');
      await shelf.cover(old, '');
      await shelf.cleanup();
      expect(await cover.exists(), true);
      expect(await File(await path(next)).exists(), true);
      expect((await store.bookVersion(next)).isCurrent, true);
      expect((await store.bookVersion(next)).parentBookId, old);
      expect(
        await store.customSelect('PRAGMA foreign_key_check').get(),
        isEmpty,
      );
    },
  );
}
