import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/core/source_fingerprint.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/book_storage.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/ui/book_storage_page.dart';
import 'package:bandu_reader/ui/book_versions_page.dart';
import 'package:crypto/crypto.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'helpers/real_ui_wait.dart';
import 'helpers/reveal_control.dart';

class _HeldStorage extends BookStorage {
  _HeldStorage(super.store, super.root);
  final release = Completer<void>(), finished = Completer<void>();
  @override
  Future<FamilyStorageUsage> familyUsage(
    int bookId, {
    bool Function()? cancelled,
    void Function(int, int)? onProgress,
  }) async {
    try {
      await release.future;
      if (cancelled?.call() == true) throw StateError('已取消');
      return await super.familyUsage(
        bookId,
        cancelled: cancelled,
        onProgress: onProgress,
      );
    } finally {
      if (!finished.isCompleted) finished.complete();
    }
  }
}

void main() {
  Future<(int, int, File, File)> seed(ReaderStore store, Directory root) async {
    Future<int> book(String name, String text) async {
      final file = File('${root.path}/originals/$name.txt');
      await file.parent.create(recursive: true);
      await file.writeAsString(text);
      final id = await store.addBook('版本占用测试', file.path);
      await store.addBlocks(id, [TextBlock(0, 0, text)]);
      await store.setState(id, 'ready');
      await store.saveOriginalFingerprint(
        id,
        '版本占用测试.txt',
        'txt',
        SourceFingerprint(
          sha256.convert(utf8.encode(text)).toString(),
          utf8.encode(text).length,
        ),
      );
      return id;
    }

    final old = await book('old', '银狐沿河岸前行。'),
        current = await book('current', '新增序言。银狐沿河岸前行。');
    await store.publishSourceVersion(
      await store.sourceUpdateTarget(old),
      current,
    );
    final png = await File('test/fixtures/epub-image-only/green.png')
        .readAsBytes();
    final a = File('${root.path}/originals/.bandu-epub-cache/old.txt/a.png'),
        b = File('${root.path}/originals/.bandu-epub-cache/current.txt/b.png');
    await a.parent.create(recursive: true);
    await a.writeAsBytes(png);
    await b.parent.create(recursive: true);
    await b.writeAsBytes(png);
    return (old, current, a, b);
  }

  for (final size in [
    const Size(393, 852),
    const Size(852, 393),
    const Size(800, 1280),
    const Size(1280, 800),
  ]) {
    for (final platform in [TargetPlatform.windows, TargetPlatform.android]) {
      testWidgets(
        'family totals and old-version cache cleanup preserve both originals $size $platform',
        (tester) async {
          tester.view.physicalSize = size;
          tester.view.devicePixelRatio = 1;
          addTearDown(tester.view.resetPhysicalSize);
          addTearDown(tester.view.resetDevicePixelRatio);
          final root = (await tester.runAsync(
            () => Directory.systemTemp.createTemp('bandu-family-storage-ui-'),
          ))!;
          final store = ReaderStore.forTest(NativeDatabase.memory());
          final data = (await tester.runAsync(() => seed(store, root)))!;
          try {
            await tester.pumpWidget(
              MaterialApp(
                home: BookStorageDetailPage(
                  storage: BookStorage(store, root),
                  bookId: data.$2,
                ),
              ),
            );
            await waitForRealUi(
              tester,
              () =>
                  find
                      .byKey(const ValueKey('family-storage-heading'))
                      .evaluate()
                      .isNotEmpty &&
                  find.byType(LinearProgressIndicator).evaluate().isEmpty,
            );
            expect(find.text('全书合计 · 2 个原文版本'), findsOneWidget);
            final versions = find.byKey(
              const ValueKey('family-version-breakdown'),
            );
            await revealControl(tester, versions);
            await tester.tap(versions);
            await waitForRealUi(
              tester,
              () =>
                  find.byType(BookVersionsPage).evaluate().isNotEmpty &&
                  find
                      .byKey(ValueKey('source-version-${data.$1}'))
                      .evaluate()
                      .isNotEmpty,
            );
            await tester.pumpAndSettle();
            expect(
              find.byKey(const ValueKey('source-version-import')),
              findsNothing,
            );
            final old = find.byKey(ValueKey('source-version-${data.$1}'));
            await revealControl(tester, old);
            await tester.tap(old);
            await waitForRealUi(
              tester,
              () =>
                  find.text('仅统计此原文版本；其他版本与历史保留。').evaluate().isNotEmpty &&
                  find.byType(LinearProgressIndicator).evaluate().isEmpty,
            );
            await tester.pumpAndSettle();
            final detail = tester.widget<BookStorageDetailPage>(
              find.byType(BookStorageDetailPage),
            );
            expect(detail.bookId, data.$1);
            expect(detail.sourceOnly, true);
            final clean = find.text('预览图片缓存清理');
            await revealControl(tester, clean);
            await tester.tap(clean);
            await waitForRealUi(
              tester,
              () => find.text('确认清理缓存').evaluate().isNotEmpty,
            );
            await tester.pump(const Duration(milliseconds: 350));
            await tester.tap(find.text('确认清理缓存'));
            await waitForRealUi(
              tester,
              () =>
                  find
                      .byKey(const ValueKey('book-storage-message'))
                      .evaluate()
                      .isNotEmpty &&
                  find.byType(LinearProgressIndicator).evaluate().isEmpty,
            );
            expect(await tester.runAsync(data.$3.exists), false);
            expect(await tester.runAsync(data.$4.exists), true);
            expect(
              await tester.runAsync(
                () => File('${root.path}/originals/old.txt').readAsString(),
              ),
              '银狐沿河岸前行。',
            );
            expect(
              await tester.runAsync(
                () => File('${root.path}/originals/current.txt').readAsString(),
              ),
              '新增序言。银狐沿河岸前行。',
            );
            expect(
              (await tester.runAsync(() => store.bookVersionPage(data.$2)))!
                  .length,
              2,
            );
            expect(
              (await tester.runAsync(() => store.usageTotals()))!.attempts,
              0,
            );
            expect(tester.takeException(), isNull);
          } finally {
            await tester.pumpWidget(const SizedBox.shrink());
            await tester.runAsync(store.close);
            await tester.runAsync(() => root.delete(recursive: true));
          }
        },
        variant: TargetPlatformVariant.only(platform),
      );
    }
  }
  testWidgets(
    'cancelling a slow family measurement enables navigation and refresh without stale results',
    (tester) async {
      final root = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('bandu-family-storage-cancel-'),
      ))!;
      final store = ReaderStore.forTest(NativeDatabase.memory());
      final data = (await tester.runAsync(() => seed(store, root)))!;
      final held = _HeldStorage(store, root);
      try {
        await tester.pumpWidget(
          MaterialApp(
            home: BookStorageDetailPage(storage: held, bookId: data.$2),
          ),
        );
        await waitForRealUi(
          tester,
          () => find.text('停止统计').evaluate().isNotEmpty,
        );
        await tester.tap(find.text('停止统计'));
        await tester.pump();
        expect(find.text('统计已取消，原文与记录保留。'), findsOneWidget);
        held.release.complete();
      await waitForRealUi(tester, () => held.finished.isCompleted);
        await tester.pump();
        expect(
          find.byKey(const ValueKey('family-storage-heading')),
          findsNothing,
        );
        final refresh = find.text('刷新本书占用');
        await revealControl(tester, refresh);
        await tester.tap(refresh);
        await waitForRealUi(
          tester,
          () =>
              find
                  .byKey(const ValueKey('family-storage-heading'))
                  .evaluate()
                  .isNotEmpty &&
              find.byType(LinearProgressIndicator).evaluate().isEmpty,
        );
        expect(find.text('统计已取消，原文与记录保留。'), findsNothing);
        expect(await tester.runAsync(data.$3.exists), true);
        expect(await tester.runAsync(data.$4.exists), true);
        expect(tester.takeException(), isNull);
      } finally {
        if (!held.release.isCompleted) held.release.complete();
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.runAsync(store.close);
        await tester.runAsync(() => root.delete(recursive: true));
      }
    },
  );
}
