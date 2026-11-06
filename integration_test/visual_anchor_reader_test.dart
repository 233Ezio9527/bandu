import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/core/epub_visual_position.dart';
import 'package:bandu_reader/data/book_import.dart';
import 'package:bandu_reader/data/chapter_rules.dart';
import 'package:bandu_reader/data/library_backup.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/shelf_repository.dart';
import 'package:bandu_reader/main.dart';
import 'package:bandu_reader/ui/continuous_reader.dart';
import 'package:bandu_reader/ui/epub_surface.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import '../test/epub_ingest_test.dart' show fixture;
import 'analysis_reader_test.dart' show until, screenshot;

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  WidgetController.hitTestWarningShouldBeFatal = true;
  testWidgets(
    'native merged image chapter resumes the exact visual source and backs it up',
    (tester) async {
      const output = String.fromEnvironment('BANDU_TEST_OUTPUT');
      if (output.isEmpty) {
        throw StateError('Owned output required');
      }
      final root = await Directory(output).createTemp('visual-anchor-v053-'),
          originals = Directory('${root.path}/originals'),
          capture = GlobalKey();
      final assets = <String, List<int>>{};
      for (var i = 0; i < 3; i++) {
        assets['OEBPS/Images/page$i.png'] = await File(
          'test/fixtures/visual-anchors/page$i.png',
        ).readAsBytes();
      }
      final source = await fixture(
        root,
        assets: assets,
        documents: [
          for (var i = 0; i < 3; i++)
            '<svg xmlns:xlink="http://www.w3.org/1999/xlink"><image xlink:href="../Images/page$i.png"/></svg>',
        ],
      );
      final store = ReaderStore(File('${root.path}/reader.sqlite')),
          shelf = ShelfRepository(store, root);
      var requests = 0;
      Future<String> hash(String path) async =>
          (await sha256.bind(File(path).openRead()).first).toString();
      Future<void> aligned(
        EpubVisualPosition visual,
      ) => until(tester, () async {
        if (find.byType(EpubSurface).evaluate().length != 1) {
          return false;
        }
        final state = tester.state<EpubSurfaceState>(find.byType(EpubSurface));
        final point = state.pointForAnchor(
          SourceAnchor(visual.offset, 0, visual: visual),
        );
        if (point == null || find.byType(ContinuousReader).evaluate().isEmpty) {
          return false;
        }
        final viewport = tester.getRect(find.byType(ContinuousReader));
        return (point.dy - viewport.top - 28).abs() < 5;
      });
      try {
        final result = await BookImportJob(
          store,
          originals,
        ).run('合并图片定位.epub', source.openRead());
        expect(result.status, BookImportStatus.imported, reason: result.error);
        final id = result.bookId!,
            book = (await shelf.byId(result.bookId!))!.book;
        await store.mergeChapterWithNext(
          book,
          (await store.chapters(id)).first,
        );
        await store.mergeChapterWithNext(
          book,
          (await store.chapters(id)).first,
        );
        const initial = EpubVisualPosition(
          offset: 0,
          document: 'OEBPS/Text/第1.xhtml',
          resource: 'OEBPS/Images/page1.png',
          fraction: .35,
        );
        await shelf.saveEpubVisualPosition(id, initial);
        await store.saveReadingState(
          id,
          const ReadingState(offset: 0, chapterOrdinal: 0, fontSize: 24),
        );
        final beforeHash = await hash(book.path);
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
        final open = find.byKey(ValueKey('shelf-open-$id'));
        await until(tester, () async => open.evaluate().isNotEmpty);
        await tester.tap(open);
        await aligned(initial);
        await tester.pumpAndSettle();
        await screenshot(capture, '${root.path}/restored-second-image.png');
        await tester.timedDrag(
          find.byType(ContinuousReader),
          const Offset(0, -80),
          const Duration(milliseconds: 1200),
        );
        await tester.pumpAndSettle();
        await until(tester, () async {
          final saved = await shelf.epubVisualPosition(id);
          return saved != null &&
              saved.document == initial.document &&
              (saved.fraction - initial.fraction).abs() > .03;
        });
        final saved = (await shelf.epubVisualPosition(id))!;
        await tester.pumpAndSettle();
        await screenshot(capture, '${root.path}/scrolled-within-image.png');
        await tester.tap(
          find.byWidgetPredicate((w) => w is IconButton && w.tooltip == '返回书架'),
        );
        await until(tester, () async => open.evaluate().isNotEmpty);
        await tester.tap(open);
        await aligned(saved);
        await tester.pumpAndSettle();
        await screenshot(capture, '${root.path}/reopened-same-image.png');
        expect(await hash(book.path), beforeHash);
        final backup = LibraryBackup(store, root, root),
            archive = await backup.create(Directory('${root.path}/backup'));
        final preview = await backup.inspect(archive),
            restored = ReaderStore(File('${preview.directory}/reader.sqlite'));
        final finalVisual = (await shelf.epubVisualPosition(id))!;
        try {
          final restoredVisual = (await ShelfRepository(
            restored,
            Directory(preview.directory),
          ).epubVisualPosition(id))!;
          expect(restoredVisual.toJson(), finalVisual.toJson());
        } finally {
          await restored.close();
        }
        expect((await store.readStatistics(id)).units, 0);
        expect((await store.usageTotals()).attempts, 0);
        expect(requests, 0);
        expect(tester.takeException(), null);
        await File('${root.path}/report.json').writeAsString(
          jsonEncode({
            'verified': true,
            'synthetic': true,
            'realRequests': requests,
            'schema': store.schemaVersion,
            'bookId': id,
            'path': book.path,
            'sourceSha256': beforeHash,
            'savedVisual': finalVisual.toJson(),
            'restored': preview.directory,
            'backup': archive.path,
            'textUnits': book.units,
            'normalAppEntryUsed': true,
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
