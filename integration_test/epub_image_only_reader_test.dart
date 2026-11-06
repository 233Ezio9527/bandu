import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/ai/key_vault.dart';
import 'package:bandu_reader/data/book_import.dart';
import 'package:bandu_reader/data/library_backup.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/main.dart';
import 'package:bandu_reader/ui/epub_surface.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import '../test/epub_ingest_test.dart' show fixture;
import 'analysis_reader_test.dart' show screenshot, until;
import 'epub_chapter_members_reader_test.dart' show card;

class _ImageVault implements KeyVault {
  int reads = 0;
  @override
  Future<String?> read(String id) async {
    reads++;
    throw StateError('Image reading has no text AI');
  }

  @override
  Future<void> write(String id, String value) async =>
      throw StateError('Not used');
  @override
  Future<void> delete(String id) async => throw StateError('Not used');
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  WidgetController.hitTestWarningShouldBeFatal = true;
  testWidgets(
    'native complete app opens and restores an entirely SVG-image EPUB without text AI',
    (tester) async {
      const output = String.fromEnvironment('BANDU_TEST_OUTPUT');
      if (output.isEmpty) throw StateError('Owned root required');
      final root = await Directory(output).createTemp('image-only-v050-');
      final store = ReaderStore(File('${root.path}/reader.sqlite'));
      final capture = GlobalKey(), vault = _ImageVault();
      var requests = 0;
      String? displayed() {
        final matches = find.byType(EpubSurface);
        if (matches.evaluate().length != 1) return null;
        final runs = tester
            .widget<EpubSurface>(matches)
            .window
            .presentation
            .where((r) => r.image != null);
        return runs.length == 1 ? runs.single.document : null;
      }

      Finder icon(String tooltip) => find.byWidgetPredicate(
        (w) => w is IconButton && w.tooltip == tooltip,
      );
      try {
        final source = await fixture(
          root,
          documents: [
            '<svg xmlns:xlink="http://www.w3.org/1999/xlink"><image xlink:href="../Images/a.png"/></svg>',
            '<svg xmlns:xlink="http://www.w3.org/1999/xlink"><image xlink:href="../Images/b.png"/></svg>',
          ],
          assets: {
            'OEBPS/Images/a.png': await card(
              'A - first picture chapter',
              const Color(0xff216c69),
            ),
            'OEBPS/Images/b.png': await card(
              'B - second picture chapter',
              const Color(0xff955321),
            ),
          },
        );
        final imported = await BookImportJob(
          store,
          Directory('${root.path}/originals'),
        ).run('纯图阅读.epub', source.openRead());
        expect(
          imported.status,
          BookImportStatus.imported,
          reason: imported.error,
        );
        final book = (await store.books()).single;
        expect(book.units, 0);
        expect(book.blocks, 0);
        final hash = (await sha256.bind(File(book.path).openRead()).first)
            .toString();
        await store.saveReadingState(
          book.id,
          const ReadingState(offset: 0, fontSize: 24, chapterOrdinal: 1),
        );
        await tester.pumpWidget(
          RepaintBoundary(
            key: capture,
            child: BanduApp(
              store: store,
              library: Directory('${root.path}/originals'),
              container: root,
              vault: vault,
              requestFactory: () {
                requests++;
                throw StateError('No network');
              },
            ),
          ),
        );
        await until(
          tester,
          () async => find
              .byKey(ValueKey('shelf-open-${book.id}'))
              .evaluate()
              .isNotEmpty,
        );
        await tester.tap(find.byKey(ValueKey('shelf-open-${book.id}')));
        await until(
          tester,
          () async =>
              displayed() == 'OEBPS/Text/第1.xhtml' &&
              find.byType(Image).evaluate().isNotEmpty,
        );
        await tester.pumpAndSettle();
        await screenshot(capture, '${root.path}/second-chapter.png');
        expect(
          tester
              .widget<OutlinedButton>(
                find.byKey(const ValueKey('explain-visible')),
              )
              .onPressed,
          isNull,
        );
        await tester.tap(icon('上一章'));
        await until(tester, () async => displayed() == 'OEBPS/Text/第0.xhtml');
        await tester.pumpAndSettle();
        await screenshot(capture, '${root.path}/first-chapter.png');
        await until(
          tester,
          () async =>
              (await store.readingVisits(bookId: book.id))
                  .any((visit) => visit.chapterOrdinal == 0),
        );
        await tester.tap(icon('下一章'));
        await until(tester, () async => displayed() == 'OEBPS/Text/第1.xhtml');
        await tester.tap(icon('返回书架'));
        await until(
          tester,
          () async => find
              .byKey(ValueKey('shelf-open-${book.id}'))
              .evaluate()
              .isNotEmpty,
        );
        final saved = await store.readingState(book.id);
        expect(saved.chapterOrdinal, 1);
        expect(saved.offset, 0);
        expect(saved.fontSize, 24);
        await tester.tap(find.byKey(ValueKey('shelf-open-${book.id}')));
        await until(tester, () async => displayed() == 'OEBPS/Text/第1.xhtml');
        await tester.pumpAndSettle();
        await screenshot(capture, '${root.path}/restored-chapter.png');
        final backup = LibraryBackup(store, root, root);
        final archive = await backup.create(Directory('${root.path}/backup'));
        final preview = await backup.inspect(archive);
        final restored = ReaderStore(
          File('${preview.directory}/reader.sqlite'),
        );
        try {
          expect((await restored.books()).single.units, 0);
          expect((await restored.readingState(book.id)).chapterOrdinal, 1);
          expect((await restored.chapters(book.id)), hasLength(2));
        } finally {
          await restored.close();
        }
        expect((await store.readStatistics(book.id)).units, 0);
        expect((await store.usageTotals()).attempts, 0);
        expect(requests, 0);
        expect(vault.reads, 0);
        expect(
          (await sha256.bind(File(book.path).openRead()).first).toString(),
          hash,
        );
        expect(tester.takeException(), isNull);
        await File('${root.path}/report.json').writeAsString(
          jsonEncode({
            'verified': true,
            'syntheticOnly': true,
            'realApiRequests': 0,
            'generationAttempts': requests,
            'vaultReads': vault.reads,
            'schema': store.schemaVersion,
            'source': book.path,
            'sourceSha256': hash,
            'sourceUnits': 0,
            'canonicalBlocks': 0,
            'readUnits': 0,
            'bookId': book.id,
            'savedChapterOrdinal': saved.chapterOrdinal,
            'savedOffset': saved.offset,
            'savedFontSize': saved.fontSize,
            'backup': archive.path,
            'restored': preview.directory,
            'textAiButtonDisabled': true,
            'decodedImageAndFullAppReaderVerified': true,
            'partialProfileNotReleaseMemory': true,
          }),
        );
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
        await waitForEpubImages();
        await store.close();
      }
    },
  );
}
