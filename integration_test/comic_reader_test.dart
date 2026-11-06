import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/data/book_import.dart';
import 'package:bandu_reader/data/comic_options.dart';
import 'package:bandu_reader/data/library_backup.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/shelf_repository.dart';
import 'package:bandu_reader/main.dart';
import 'package:bandu_reader/ui/comic_surface.dart';
import 'package:bandu_reader/ui/comic_images.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart' hide captureImage;
import 'package:integration_test/integration_test.dart';

import 'navigation_tools_reader_test.dart' show captureImage, settle, until;

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  WidgetController.hitTestWarningShouldBeFatal = true;
  testWidgets(
    'native comic lazy images, spread, reverse, portrait scroll, anchors and portable backup',
    (tester) async {
      const output = String.fromEnvironment('BANDU_TEST_OUTPUT');
      const input = String.fromEnvironment('BANDU_FIXTURE');
      final scratch = await (await Directory(output).create(recursive: true))
          .createTemp('comics-v018-');
      final store = ReaderStore(File('${scratch.path}/reader.sqlite'));
      final originals = Directory('${scratch.path}/originals');
      final repo = ShelfRepository(store, scratch);
      final boundary = GlobalKey();
      var requests = 0;
      final watch = Stopwatch()..start();
      tester.testTextInput.register();
      try {
        final result = await BookImportJob(
          store,
          originals,
        ).run('合成漫画1000页.cbz', File(input).openRead());
        expect(result.status, BookImportStatus.imported, reason: result.error);
        final id = result.bookId!;
        final book = (await repo.byId(id))!.book;
        expect(book.kind, 'comic');
        expect(book.units, 1000);
        final importMs = watch.elapsedMilliseconds;
        await tester.pumpWidget(
          RepaintBoundary(
            key: boundary,
            child: BanduApp(
              store: store,
              library: originals,
              container: scratch,
              requestFactory: () {
                requests++;
                throw StateError('Network disabled');
              },
            ),
          ),
        );
        await settle(tester);
        await tester.tap(find.text(book.title));
        await until(
          tester,
          () async =>
              find.byKey(const ValueKey('comic-image-0')).evaluate().isNotEmpty,
        );
        await settle(tester);
        await captureImage(boundary, '${scratch.path}/single.png');
        expect(find.text('解释当前内容'), findsNothing);
        await tester.tap(find.byTooltip('下一页'));
        await until(
          tester,
          () async =>
              find.byKey(const ValueKey('comic-image-1')).evaluate().isNotEmpty,
        );
        await tester.tap(find.byTooltip('漫画阅读设置'));
        await settle(tester);
        await tester.tap(find.text('横屏双页'));
        await tester.tap(find.text('保存'));
        await until(
          tester,
          () async =>
              find.byKey(const ValueKey('comic-image-2')).evaluate().isNotEmpty,
        );
        await settle(tester);
        await captureImage(boundary, '${scratch.path}/spread.png');
        await tester.tap(find.byTooltip('返回书架'));
        await settle(tester);
        expect((await repo.comicPosition(id, 1000)).page, 1);
        await repo.saveComicReading(
          id,
          const ComicReadingOptions(
            mode: 'scroll',
            fit: 'width',
            reverse: true,
          ),
        );
        await repo.saveComicPosition(
          id,
          const ComicPosition(500, fraction: .35),
        );
        await tester.binding.setSurfaceSize(const Size(390, 780));
        await tester.tap(find.text(book.title));
        await until(
          tester,
          () async => find
              .byKey(const ValueKey('comic-image-500'))
              .evaluate()
              .isNotEmpty,
        );
        await settle(tester);
        await captureImage(boundary, '${scratch.path}/portrait.png');
        expect(find.byKey(const ValueKey('comic-scroll')), findsOneWidget);
        expect(find.byTooltip('下一页'), findsNothing);
        await tester.drag(
          find.byKey(const ValueKey('comic-scroll')),
          const Offset(0, -400),
        );
        await settle(tester);
        await tester.tap(find.byTooltip('返回书架'));
        await settle(tester);
        final saved = await repo.comicPosition(id, 1000);
        expect(saved.page, lessThanOrEqualTo(500));
        await tester.tap(find.text(book.title));
        await until(
          tester,
          () async => find.byType(ComicSurface).evaluate().isNotEmpty,
        );
        await settle(tester);
        await captureImage(boundary, '${scratch.path}/restored.png');
        await tester.tap(find.byTooltip('返回书架'));
        await settle(tester);
        final restored = await repo.comicPosition(id, 1000);
        expect(restored.page, saved.page);
        expect(restored.fraction, closeTo(saved.fraction, .02));
        await tester.binding.setSurfaceSize(null);
        await tester.pumpWidget(const SizedBox.shrink());
        await waitForComicImages();
        final backup = LibraryBackup(store, scratch, scratch);
        final file = await backup.create(Directory('${scratch.path}/backup'));
        final preview = await backup.inspect(file);
        expect(preview.books, 1);
        expect(preview.metadata['schema'], 16);
        expect(requests, 0);
        await File('${scratch.path}/report.json').writeAsString(
          const JsonEncoder.withIndent('  ').convert({
            'verified': true,
            'synthetic': true,
            'bookId': id,
            'pages': book.units,
            'originalBytes': await File(book.path).length(),
            'importMs': importMs,
            'saved': saved.toJson(),
            'restored': restored.toJson(),
            'backup': file.path,
            'restore': preview.directory,
            'schema': preview.metadata['schema'],
            'requests': requests,
            'peakRssMiB': ProcessInfo.maxRss / 1048576,
            'limits': 'Windows Profile software rendering; portrait constraints simulate layout, not Android hardware or SAF picker.',
          }),
        );
      } finally {
        await tester.binding.setSurfaceSize(null);
        tester.testTextInput.unregister();
        await tester.pumpWidget(const SizedBox.shrink());
        await waitForComicImages();
        await store.close();
      }
    },
  );
}
