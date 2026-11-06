import 'dart:io';

import 'package:bandu_reader/data/book_import.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/main.dart';
import 'package:bandu_reader/ui/epub_surface.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'epub_ingest_test.dart' show fixture;
import 'epub_presentation_test.dart' show pixel;
import 'helpers/reveal_control.dart';
import 'reading_workflow_test.dart' show closeTestStore, settleDatabase;

void main() {
  testWidgets(
    'reopening a final image chapter preserves its saved EOF position',
    (tester) async {
      final root = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('bandu-image-restore-'),
      ))!;
      final store = ReaderStore.forTest(NativeDatabase.memory());
      try {
        await tester.runAsync(() async {
          final source = await fixture(
            root,
            documents: [
              '<h1>正文</h1><p>银狐沿河前行。</p>',
              '<svg xmlns:xlink="http://www.w3.org/1999/xlink"><image xlink:href="../Images/cover.png"/></svg>',
            ],
            assets: {'OEBPS/Images/cover.png': pixel},
          );
          final id = (await BookImportJob(
            store,
            Directory('${root.path}/originals'),
          ).run('图片边界.epub', source.openRead())).bookId!;
          final book = (await store.books()).single,
              last = (await store.chapters(id)).last;
          await store.saveReadingState(
            id,
            ReadingState(offset: book.units, chapterOrdinal: last.ordinal),
          );
        });
        await tester.pumpWidget(
          BanduApp(store: store, library: Directory('${root.path}/originals')),
        );
        await settleDatabase(tester);
        await revealControl(tester, find.text('图片边界'));
        await tester.tap(find.text('图片边界'));
        await settleDatabase(tester);
        final surface = tester.widget<EpubSurface>(find.byType(EpubSurface)),
            book = (await tester.runAsync(store.books))!.single;
        expect(surface.window.start, book.units);
        expect(surface.window.text, isEmpty);
        expect(
          surface.window.presentation
              .where((r) => r.image != null)
              .single
              .document,
          'OEBPS/Text/第1.xhtml',
        );
        expect(tester.takeException(), isNull);
        await tester.tap(find.byTooltip('返回书架'));
        await settleDatabase(tester);
        final saved = (await tester.runAsync(
          () => store.readingState(book.id),
        ))!;
        expect(saved.offset, book.units);
        await revealControl(tester, find.text('图片边界'));
        await tester.tap(find.text('图片边界'));
        await settleDatabase(tester);
        expect(
          tester.widget<EpubSurface>(find.byType(EpubSurface)).window.start,
          book.units,
        );
        expect(find.textContaining('阅读位置保存失败'), findsNothing);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await closeTestStore(tester, store);
        var imagesDone = false;
        waitForEpubImages().then((_) => imagesDone = true);
        for (var i = 0; i < 200 && !imagesDone; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 10));
        }
        expect(imagesDone, true);
        await tester.runAsync(() => root.delete(recursive: true));
      }
    },
  );
}
