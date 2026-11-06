import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/data/book_storage.dart';
import 'package:bandu_reader/data/library_backup.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/shelf_repository.dart';
import 'package:bandu_reader/main.dart';
import 'package:bandu_reader/ui/book_storage_page.dart';
import 'package:bandu_reader/ui/comic_images.dart';
import 'package:bandu_reader/ui/comic_surface.dart';
import 'package:crypto/crypto.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import '../test/helpers/picker_stub.dart';
import 'analysis_reader_test.dart' show until, reveal, screenshot;

class _FolderPicker extends FixturePicker {
  _FolderPicker(this.directory) : super(const []);
  final String directory;
  @override
  Future<String?> getDirectoryPath({
    String? dialogTitle,
    bool lockParentWindow = false,
    String? initialDirectory,
  }) async => directory;
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  WidgetController.hitTestWarningShouldBeFatal = true;
  testWidgets(
    'native folder update, logical storage and independent version cache cleanup',
    (tester) async {
      const output = String.fromEnvironment('BANDU_TEST_OUTPUT');
      if (output.isEmpty) throw StateError('Owned output required');
      final root = await Directory(output).createTemp('folder-storage-v052-'),
          originals = Directory('${root.path}/originals'),
          selected = await Directory('${root.path}/漫画.v1').create();
      await File('test/fixtures/comics/page1.png')
          .copy('${selected.path}/1.png');
      final store = ReaderStore(File('${root.path}/reader.sqlite')),
          shelf = ShelfRepository(store, root),
          capture = GlobalKey();
      FilePicker.platform = _FolderPicker(selected.path);
      var requests = 0;
      Future<void> importFolder() async {
        await tester.tap(find.byTooltip('更多'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('导入图片文件夹'));
      }

      int? displayed() => find.byType(ComicSurface).evaluate().length == 1
          ? tester.widget<ComicSurface>(find.byType(ComicSurface)).book.id
          : null;
      Future<String> hash(String path) async =>
          (await sha256.bind(File(path).openRead()).first).toString();
      try {
        await tester.pumpWidget(
          RepaintBoundary(
            key: capture,
            child: BanduApp(
              store: store,
              library: originals,
              container: root,
              requestFactory: () {
                requests++;
                throw StateError('Network disabled');
              },
            ),
          ),
        );
        await tester.pumpAndSettle();
        await importFolder();
        await until(tester, () async => displayed() != null);
        final old = displayed()!,
            oldBook = (await shelf.byId(displayed()!))!.book,
            beforeHash = await hash(
              (await shelf.byId(displayed()!))!.book.path,
            );
        await File('test/fixtures/comics/page2.png')
            .copy('${selected.path}/2.png');
        await importFolder();
        final update = find.byKey(ValueKey('source-import-update-$old'));
        await until(tester, () async => update.evaluate().isNotEmpty);
        await tester.pump(const Duration(milliseconds: 350));
        await tester.tap(update);
        await tester.pump(const Duration(milliseconds: 200));
        await screenshot(capture, '${root.path}/folder-update-choice.png');
        await tester.tap(find.byKey(const ValueKey('source-import-confirm')));
        await until(
          tester,
          () async => displayed() != null && displayed() != old,
        );
        final next = displayed()!,
            nextBook = (await shelf.byId(displayed()!))!.book;
        await tester.pumpAndSettle();
        await screenshot(capture, '${root.path}/new-comic-reader.png');
        expect((await shelf.page()).total, 1);
        expect(await store.comicPages(old, start: 0), hasLength(1));
        expect(await store.comicPages(next, start: 0), hasLength(2));
        // Separate synthetic caches in the production cache namespaces.
        final cache = BookStorage(store, root);
        Future<File> cached(String path) async {
          final file = File(
            '${root.path}/originals/.bandu-epub-cache/${path.split(RegExp(r'[/\\]')).last}/owned.png',
          );
          await file.parent.create(recursive: true);
          return File('test/fixtures/comics/page1.png').copy(file.path);
        }

        final oldCache = await cached(oldBook.path),
            newCache = await cached(nextBook.path);
        unawaited(
          Navigator.of(tester.element(find.byType(ComicSurface))).push<void>(
            MaterialPageRoute(
              builder: (_) =>
                  BookStorageDetailPage(storage: cache, bookId: next),
            ),
          ),
        );
        await until(
          tester,
          () async =>
              find.text('全书合计 · 2 个原文版本').evaluate().isNotEmpty &&
              find.byType(LinearProgressIndicator).evaluate().isEmpty,
        );
        await tester.pumpAndSettle();
        await screenshot(capture, '${root.path}/logical-storage.png');
        await reveal(
          tester,
          find.byKey(const ValueKey('family-version-breakdown')),
        );
        await tester.tap(
          find.byKey(const ValueKey('family-version-breakdown')),
        );
        await until(
          tester,
          () async =>
              find.byKey(ValueKey('source-version-$old')).evaluate().isNotEmpty,
        );
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(ValueKey('source-version-$old')));
        await until(
          tester,
          () async =>
              find.text('仅统计此原文版本；其他版本与历史保留。').evaluate().isNotEmpty &&
              find.byType(LinearProgressIndicator).evaluate().isEmpty,
        );
        await tester.pumpAndSettle();
        await reveal(tester, find.text('预览图片缓存清理'));
        await tester.tap(find.text('预览图片缓存清理'));
        await until(
          tester,
          () async => find.text('确认清理缓存').evaluate().isNotEmpty,
        );
        await tester.pump(const Duration(milliseconds: 350));
        await screenshot(capture, '${root.path}/old-cache-preview.png');
        await tester.tap(find.text('确认清理缓存'));
        await until(
          tester,
          () async =>
              !await oldCache.exists() &&
              find.byType(LinearProgressIndicator).evaluate().isEmpty,
        );
        expect(await newCache.exists(), true);
        expect(await hash(oldBook.path), beforeHash);
        final backup = LibraryBackup(store, root, root),
            archive = await backup.create(Directory('${root.path}/backup'));
        final preview = await backup.inspect(archive);
        expect(preview.logicalBooks, 1);
        expect(preview.sourceVersions, 2);
        final restored = ReaderStore(
          File('${preview.directory}/reader.sqlite'),
        );
        try {
          expect((await restored.bookVersion(old)).currentBookId, next);
        } finally {
          await restored.close();
        }
        expect((await store.usageTotals()).attempts, 0);
        expect(requests, 0);
        expect(tester.takeException(), null);
        await File('${root.path}/report.json').writeAsString(
          jsonEncode({
            'verified': true,
            'schema': store.schemaVersion,
            'synthetic': true,
            'oldBookId': old,
            'newBookId': next,
            'oldPath': oldBook.path,
            'newPath': nextBook.path,
            'oldSha256': beforeHash,
            'newSha256': await hash(nextBook.path),
            'oldCache': oldCache.path,
            'newCache': newCache.path,
            'backup': archive.path,
            'restored': preview.directory,
            'logicalBooks': preview.logicalBooks,
            'sourceVersions': preview.sourceVersions,
            'realRequests': requests,
            'normalAppEntryUsed': true,
          }),
        );
      } finally {
        FilePicker.platform = FixturePicker(const []);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
        await waitForComicImages();
        await store.close();
      }
    },
  );
}
