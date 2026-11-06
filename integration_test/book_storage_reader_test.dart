import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/data/book_import.dart';
import 'package:bandu_reader/data/book_storage.dart';
import 'package:bandu_reader/data/library_backup.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/ui/book_storage_page.dart';
import 'package:bandu_reader/ui/library_maintenance.dart';
import 'package:bandu_reader/ui/local_font_loader.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path/path.dart' as p;

import '../test/helpers/reveal_control.dart';
import 'analysis_reader_test.dart' show screenshot, until;

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  WidgetController.hitTestWarningShouldBeFatal = true;
  testWidgets(
    'native book storage, cache preview, cancellation, cleanup and font removal',
    (tester) async {
      const output = String.fromEnvironment('BANDU_TEST_OUTPUT');
      if (output.isEmpty ||
          !RegExp(
            r'^[DR]:',
            caseSensitive: false,
          ).hasMatch(Directory(output).absolute.path)) {
        throw StateError('Owned diagnostic output required');
      }
      final root = await Directory(output).createTemp('storage-v042-');
      final originals = Directory('${root.path}/originals'),
          capture = GlobalKey();
      final store = ReaderStore(File('${root.path}/reader.sqlite'));
      try {
        const text = '银狐在河岸等候旅人。\n这一段是合成存储验证正文。';
        final raw = utf8.encode(text);
        final imported = await BookImportJob(
          store,
          originals,
        ).run('合成存储样本.txt', Stream.value(raw));
        expect(imported.status, BookImportStatus.imported);
        final id = imported.bookId!, source = (await store.books()).single.path;
        await store.saveQuote(await store.selection(id, 0, 2));
        await store.saveReadingState(
          id,
          const ReadingState(offset: 4, fontSize: 22),
        );
        final cacheRoot = Directory(
          p.join(originals.path, '.bandu-epub-cache', p.basename(source)),
        );
        await cacheRoot.create(recursive: true);
        final cached = File('${cacheRoot.path}/synthetic.bin');
        await cached.writeAsBytes(List.filled(8192, 42));
        final unrelated = File(
          '${originals.path}/.bandu-epub-cache/unrelated.txt/keep.bin',
        );
        await unrelated.parent.create(recursive: true);
        await unrelated.writeAsBytes([7, 8, 9]);
        // A trusted synthetic input, never the user's active library. Import
        // through the production bounded worker; retain no full-book string.
        const seedRoot =
            'D:/codex-toolchains/fixtures/bandu-navigation-v016-a2b5f954';
        final seedMarker = jsonDecode(
          await File('$seedRoot/report.json').readAsString(),
        ) as Map;
        if (seedMarker['verified'] != true ||
            seedMarker['units'] != 20000000 ||
            seedMarker['realRequests'] != 0) {
          throw StateError('Verified synthetic large source required');
        }
        final largeImport = await BookImportJob(store, originals).run(
          '两千万字统计样本.txt',
          File('$seedRoot/originals/navigation-20m.txt').openRead(),
        );
        expect(largeImport.status, BookImportStatus.imported);
        final largeId = largeImport.bookId!;
        final largeWatch = Stopwatch()..start();
        final largeUsage = await BookStorage(store, root).usage(largeId);
        largeWatch.stop();
        final largeFingerprint = (await store.originalFingerprint(largeId))!;
        expect(largeUsage.book.book.units, 20000000);
        expect(largeUsage.contentBytes['正文'], 56800000);
        expect(largeUsage.exclusiveFiles, 56800000);
        expect(
          largeFingerprint.fingerprint.sha256,
          '68dcc77ddd6b9e92db4ad45fa3596920cf3c0b18a0e097d52d2c518f00d1f8bb',
        );
        final fontData = await rootBundle.load(
          'assets/fonts/BanduReportSC-Regular.ttf',
        );
        final font = await store.importLocalFont(
          '可移除的合成字体',
          fontData.buffer.asUint8List(
            fontData.offsetInBytes,
            fontData.lengthInBytes,
          ),
        );
        final admittedBefore = LocalFontSession.shared.admittedBytes;
        final before = await BookStorage(store, root).usage(id);
        expect(before.exclusiveFiles, raw.length);
        expect(before.contentBytes['正文'], raw.length);
        expect(before.cache.bytes, 8192);
        await tester.pumpWidget(
          RepaintBoundary(
            key: capture,
            child: MaterialApp(
              home: LibraryMaintenancePage(
                store: store,
                root: root,
                container: root,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        await revealControl(tester, find.text('逐书存储与缓存'));
        await tester.tap(find.text('逐书存储与缓存'));
        await until(
          tester,
          () async =>
              find.text('合成存储样本').evaluate().isNotEmpty &&
              find.byType(LinearProgressIndicator).evaluate().isEmpty,
        );
        await tester.tap(find.text('合成存储样本'));
        await until(
          tester,
          () async =>
              find.byType(BookStorageDetailPage).evaluate().isNotEmpty &&
              find.byType(LinearProgressIndicator).evaluate().isEmpty,
        );
        await tester.pump(const Duration(milliseconds: 350));
        await screenshot(capture, '${root.path}/book-storage.png');
        await revealControl(tester, find.text('预览图片缓存清理'));
        await tester.tap(find.text('预览图片缓存清理'));
        await until(
          tester,
          () async => find.text('清理可重新生成的图片缓存？').evaluate().isNotEmpty,
        );
        await tester.pump(const Duration(milliseconds: 350));
        await screenshot(capture, '${root.path}/cleanup-preview.png');
        expect(await cached.exists(), true);
        await tester.tap(find.text('取消'));
        await until(
          tester,
          () async =>
              find.byType(AlertDialog).evaluate().isEmpty &&
              find.byType(LinearProgressIndicator).evaluate().isEmpty,
        );
        expect(await cached.exists(), true);
        await revealControl(tester, find.text('预览图片缓存清理'));
        await tester.tap(find.text('预览图片缓存清理'));
        await until(
          tester,
          () async => find.text('确认清理缓存').evaluate().isNotEmpty,
        );
        await tester.pump(const Duration(milliseconds: 350));
        await tester.tap(find.text('确认清理缓存'));
        await until(
          tester,
          () async =>
              find
                  .byKey(const ValueKey('book-storage-message'))
                  .evaluate()
                  .isNotEmpty &&
              tester
                      .widget<SelectableText>(
                        find.byKey(const ValueKey('book-storage-message')),
                      )
                      .data ==
                  '已清理 8.0 KiB 图片缓存' &&
              find.byType(LinearProgressIndicator).evaluate().isEmpty,
        );
        await until(
          tester,
          () async => find.byType(AlertDialog).evaluate().isEmpty,
        );
        await tester.pumpAndSettle();
        await screenshot(capture, '${root.path}/cleanup-complete.png');
        expect(await cached.exists(), false);
        expect(await unrelated.readAsBytes(), [7, 8, 9]);
        expect(await File(source).readAsBytes(), raw);
        expect((await store.quotes(id)).single.text, '银狐');
        expect((await store.readingState(id)).offset, 4);
        await tester.pageBack();
        await tester.pumpAndSettle();
        await tester.tap(find.byTooltip('字体库管理'));
        await until(
          tester,
          () async => find.text(font.name).evaluate().isNotEmpty,
        );
        await tester.tap(find.byTooltip('移除 ${font.name}'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('移除字体'));
        await until(
          tester,
          () async =>
              find.text('字体文件已移除；其他书籍及模板保持原设置').evaluate().isNotEmpty &&
              find.byType(LinearProgressIndicator).evaluate().isEmpty,
        );
        await until(
          tester,
          () async => find.byType(AlertDialog).evaluate().isEmpty,
        );
        await tester.pumpAndSettle();
        await screenshot(capture, '${root.path}/font-library.png');
        expect(await store.localFonts(), isEmpty);
        expect(LocalFontSession.shared.admittedBytes, admittedBefore);
        final backup = await LibraryBackup(
          store,
          root,
          root,
        ).create(Directory('${root.path}/backup-export'));
        final restored = await LibraryBackup(store, root, root).inspect(backup);
        await File('${root.path}/result.json').writeAsString(
          jsonEncode({
            'verified': true,
            'syntheticOnly': true,
            'version': '0.42.0',
            'schema': 25,
            'bookId': id,
            'largeBookId': largeId,
            'largeBookUnits': largeUsage.book.book.units,
            'largeSourceBytes': largeUsage.exclusiveFiles,
            'largePayloadBytes': largeUsage.contentBytes['正文'],
            'largeSourceSha256': largeFingerprint.fingerprint.sha256,
            'largeUsageMilliseconds': largeWatch.elapsedMilliseconds,
            'profileCurrentRssBytes': ProcessInfo.currentRss,
            'profilePeakRssBytes': ProcessInfo.maxRss,
            'processId': pid,
            'source': source,
            'sourceBytes': raw.length,
            'sourceSha256': sha256.convert(raw).toString(),
            'canonicalText': text,
            'exclusiveFileBytesBefore': before.exclusiveFiles,
            'canonicalPayloadBytesBefore': before.contentBytes['正文'],
            'cacheBytesBefore': before.cache.bytes,
            'cacheFilesAfter': (await BookStorage(store, root).previewCache(id))
                .files,
            'cancelPreservedCache': true,
            'unrelatedCachePreserved': true,
            'quotePreserved': true,
            'readingOffset': (await store.readingState(id)).offset,
            'fontRemovedWithoutLoading': true,
            'fontAdmissionBefore': admittedBefore,
            'fontAdmissionAfter': LocalFontSession.shared.admittedBytes,
            'backup': backup.path,
            'restored': restored.directory,
            'realApiRequests': 0,
          }),
        );
      } catch (error, stack) {
        await File('${root.path}/error.txt').writeAsString('$error\n$stack');
        rethrow;
      } finally {
        await tester.pumpWidget(const SizedBox());
        await store.close();
      }
    },
  );
}
