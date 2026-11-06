import 'dart:io';

import 'package:bandu_reader/core/source_fingerprint.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/book_import.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/shelf_repository.dart';
import 'package:bandu_reader/data/source_versions.dart';
import 'package:bandu_reader/ui/book_versions_page.dart';
import 'package:bandu_reader/ui/source_import_dialog.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'helpers/real_ui_wait.dart';
import 'helpers/reveal_control.dart';

void main() {
  const fingerprint = SourceFingerprint(
    'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
    12,
  );
  SourceVersionCandidate candidate(int id, {bool verified = true}) =>
      SourceVersionCandidate(
        BookEntry(id, '很长的同名小说标题 $id', 'source$id.txt', 10, 1, 'ready', 'text'),
        BookVersionInfo(id, id, 1, id, '', null),
        verified
            ? OriginalFingerprintEntry(id, '小说.txt', 'txt', fingerprint)
            : null,
      );
  for (final platform in [TargetPlatform.windows, TargetPlatform.android]) {
    for (final size in [
      const Size(393, 852),
      const Size(852, 393),
      const Size(800, 1280),
      const Size(1280, 800),
    ]) {
      testWidgets(
        'source decision default, cancellation and explicit update $platform $size',
        (tester) async {
          tester.view.devicePixelRatio = 1;
          tester.view.physicalSize = size;
          addTearDown(tester.view.resetPhysicalSize);
          addTearDown(tester.view.resetDevicePixelRatio);
          SourceImportDecision? result;
          final candidates = [candidate(1, verified: false), candidate(2)];
          await tester.pumpWidget(
            MaterialApp(
              theme: ThemeData(platform: platform),
              home: Builder(
                builder: (context) => Scaffold(
                  body: Center(
                    child: FilledButton(
                      onPressed: () async {
                        result = await showSourceImportDialog(
                          context,
                          candidates,
                        );
                      },
                      child: const Text('选择文件'),
                    ),
                  ),
                ),
              ),
            ),
          );
          await tester.tap(find.text('选择文件'));
          await tester.pumpAndSettle();
          final disabled = tester.widget<ListTile>(
            find.byKey(const ValueKey('source-import-update-1')),
          );
          expect(disabled.enabled, false);
          await tester.tap(find.byKey(const ValueKey('source-import-confirm')));
          await tester.pumpAndSettle();
          expect(result, isNotNull);
          expect(result!.updateBookId, isNull);
          await tester.tap(find.text('选择文件'));
          await tester.pumpAndSettle();
          await revealControl(
            tester,
            find.byKey(const ValueKey('source-import-update-2')),
          );
          await tester.tap(
            find.byKey(const ValueKey('source-import-update-2')),
          );
          await tester.pumpAndSettle();
          await tester.tap(find.byKey(const ValueKey('source-import-confirm')));
          await tester.pumpAndSettle();
          expect(result!.updateBookId, 2);
          await tester.tap(find.text('选择文件'));
          await tester.pumpAndSettle();
          await tester.tap(find.byKey(const ValueKey('source-import-cancel')));
          await tester.pumpAndSettle();
          expect(result, isNull);
          expect(tester.takeException(), isNull);
        },
      );
    }
  }

  testWidgets(
    'version history pages retained sources and chooses current update explicitly',
    (tester) async {
      final store = ReaderStore.forTest(NativeDatabase.memory());
      final shelf = ShelfRepository(store, Directory('unused-version-ui'));
      var current = await tester.runAsync(() async {
        final id = await store.addBook('版本书', 'v1.txt');
        await store.addBlocks(id, [const TextBlock(0, 0, '第一版')]);
        await store.setState(id, 'ready');
        await store.saveOriginalFingerprint(id, '版本书.txt', 'txt', fingerprint);
        return id;
      });
      for (var i = 2; i <= 23; i++) {
        current = await tester.runAsync(() async {
          final id = await store.addBook('版本书', 'v$i.txt');
          await store.addBlocks(id, [TextBlock(0, 0, '第 $i 版')]);
          await store.setState(id, 'ready');
          await store.saveOriginalFingerprint(
            id,
            '版本书.txt',
            'txt',
            SourceFingerprint(i.toRadixString(16).padLeft(64, '0'), 12),
          );
          await store.publishSourceVersion(
            await store.sourceUpdateTarget(current!),
            id,
          );
          return id;
        });
      }
      SourceVersionChoice? choice;
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () async {
                  choice = await Navigator.push<SourceVersionChoice>(
                    context,
                    MaterialPageRoute(
                      builder: (_) => BookVersionsPage(
                        store: store,
                        bookId: current!,
                        shelf: shelf,
                      ),
                    ),
                  );
                },
                child: const Text('版本'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('版本'));
      await waitForRealUi(
        tester,
        () => find.text('第 23 版 · 当前版本').evaluate().isNotEmpty,
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('下一组'));
      await waitForRealUi(
        tester,
        () => find.text('第 3 版 · 保留的旧原文').evaluate().isNotEmpty,
      );
      await tester.tap(find.text('第 1 版 · 保留的旧原文'));
      await tester.pumpAndSettle();
      expect(choice!.bookId, 1);
      expect(choice!.update, false);
      await tester.tap(find.text('版本'));
      await waitForRealUi(
        tester,
        () => find.text('第 23 版 · 当前版本').evaluate().isNotEmpty,
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('source-version-import')));
      await tester.pumpAndSettle();
      expect(choice!.bookId, current);
      expect(choice!.update, true);
      expect(
        (await tester.runAsync(() => store.readStatistics(current!)))!.units,
        0,
      );
      expect((await tester.runAsync(() => store.usageTotals()))!.attempts, 0);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(store.close);
    },
  );
}
