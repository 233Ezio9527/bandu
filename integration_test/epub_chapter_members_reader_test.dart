import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:bandu_reader/core/read_scope.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/book_import.dart';
import 'package:bandu_reader/data/chapter_rules.dart';
import 'package:bandu_reader/data/library_backup.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/ui/chapter_editor_page.dart';
import 'package:bandu_reader/ui/epub_surface.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import '../test/epub_ingest_test.dart' show fixture;
import 'analysis_reader_test.dart' show screenshot, until;

Future<List<int>> card(String label, Color color) async {
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder)
    ..drawRect(const Rect.fromLTWH(0, 0, 400, 80), Paint()..color = color);
  final builder = ui.ParagraphBuilder(ui.ParagraphStyle(fontSize: 34))
    ..pushStyle(ui.TextStyle(color: Colors.white))
    ..addText(label);
  final paragraph = builder.build()
    ..layout(const ui.ParagraphConstraints(width: 370));
  canvas.drawParagraph(paragraph, const Offset(18, 18));
  final picture = recorder.endRecording();
  final image = await picture.toImage(400, 80);
  try {
    return (await image.toByteData(format: ui.ImageByteFormat.png))!.buffer
        .asUint8List();
  } finally {
    image.dispose();
    picture.dispose();
    paragraph.dispose();
  }
}

class _Preview extends StatefulWidget {
  const _Preview(this.store, this.book);
  final ReaderStore store;
  final BookEntry book;
  @override
  State<_Preview> createState() => _PreviewState();
}

class _PreviewState extends State<_Preview> {
  ReadingWindow? window;
  @override
  void initState() {
    super.initState();
    load();
  }

  Future<void> load() async {
    final chapter = (await widget.store.chapters(widget.book.id)).first;
    final value = await widget.store.chapterWindow(widget.book.id, 0, chapter);
    if (mounted) {
      setState(() {
        window = value;
      });
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: const Text('EPUB 合成图片章节'),
      actions: [
        TextButton(
          onPressed: () async {
            await Navigator.of(context).push<bool>(
              MaterialPageRoute(
                builder: (_) => ChapterEditorPage(
                  store: widget.store,
                  book: widget.book,
                  splitOffset: 0,
                ),
              ),
            );
            await load();
          },
          child: const Text('编辑目录'),
        ),
      ],
    ),
    body: window == null
        ? const CircularProgressIndicator()
        : EpubSurface(
            key: ValueKey(window),
            window: window!,
            fontSize: 22,
            onSelection: (_) {},
          ),
  );
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  WidgetController.hitTestWarningShouldBeFatal = true;
  testWidgets(
    'native EPUB same-coordinate image merge, display, undo and portable backup',
    (tester) async {
      const output = String.fromEnvironment('BANDU_TEST_OUTPUT');
      if (output.isEmpty) throw StateError('Owned output required');
      final root = await Directory(output).createTemp('epub-members-v049-');
      final store = ReaderStore(File('${root.path}/reader.sqlite'));
      final capture = GlobalKey();
      try {
        final source = await fixture(
          root,
          documents: [
            '<svg xmlns:xlink="http://www.w3.org/1999/xlink"><image xlink:href="../Images/a.png"/></svg>',
            '<svg xmlns:xlink="http://www.w3.org/1999/xlink"><image xlink:href="../Images/b.png"/></svg>',
            '<h1>正文</h1><p>银狐沿河前行。</p>',
          ],
          assets: {
            'OEBPS/Images/a.png': await card(
              'A - first document',
              const Color(0xff216c69),
            ),
            'OEBPS/Images/b.png': await card(
              'B - second document',
              const Color(0xff955321),
            ),
          },
        );
        await BookImportJob(
          store,
          Directory('${root.path}/originals'),
        ).run('合成图片.epub', source.openRead());
        final book = (await store.books()).single;
        final digest = (await sha256.bind(File(book.path).openRead()).first)
            .toString();
        final canonical = (await store.selection(book.id, 0, book.units)).text;
        await store.saveQuote(await store.selection(book.id, 0, 2));
        await store.markRead(book.id, [const SourceRange(0, 2)]);
        await store.saveReadingState(
          book.id,
          const ReadingState(offset: 0, fontSize: 22, chapterOrdinal: 0),
        );
        await tester.pumpWidget(
          RepaintBoundary(
            key: capture,
            child: MaterialApp(home: _Preview(store, book)),
          ),
        );
        await until(
          tester,
          () async => find.byType(Image).evaluate().length == 1,
        );
        await tester.pumpAndSettle();
        await screenshot(capture, '${root.path}/before.png');
        await tester.tap(find.text('编辑目录'));
        await until(
          tester,
          () async => find.byTooltip('编辑第 1 节').evaluate().isNotEmpty,
        );
        await tester.tap(find.byTooltip('编辑第 1 节'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('与下一章合并'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('确认'));
        await until(
          tester,
          () async =>
              (await store.chapters(book.id)).length == 2 &&
              find.byType(LinearProgressIndicator).evaluate().isEmpty,
        );
        await tester.pumpAndSettle();
        await screenshot(capture, '${root.path}/merged-editor.png');
        await tester.tap(
          find.byWidgetPredicate((w) => w is IconButton && w.tooltip == '返回阅读'),
        );
        await until(
          tester,
          () async => find.byType(Image).evaluate().length == 2,
        );
        await tester.pumpAndSettle();
        await screenshot(capture, '${root.path}/merged-images.png');
      await tester.ensureVisible(find.byType(Image).last);
      await tester.pumpAndSettle();
      await screenshot(capture, '${root.path}/merged-images-b.png');
        final service = LibraryBackup(store, root, root);
        final archive = await service.create(Directory('${root.path}/backup'));
        final restored = await service.inspect(archive);
        final restoredStore = ReaderStore(
          File('${restored.directory}/reader.sqlite'),
        );
        try {
          final restoredBook = (await restoredStore.books()).single;
          final c = (await restoredStore.chapters(book.id)).first;
          expect(
            (await restoredStore.chapterWindow(
              book.id,
              0,
              c,
            )).presentation.where((r) => r.image != null),
            hasLength(2),
          );
          expect(await restoredStore.undoChapterPreview(restoredBook), true);
          expect((await restoredStore.chapters(book.id)), hasLength(3));
        } finally {
          await restoredStore.close();
        }
        await tester.tap(find.text('编辑目录'));
        await until(
          tester,
          () async => find.text('撤销上次').evaluate().isNotEmpty,
        );
        await tester.tap(find.text('撤销上次'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('确认'));
        await until(
          tester,
          () async =>
              (await store.chapters(book.id)).length == 3 &&
              find.byType(LinearProgressIndicator).evaluate().isEmpty,
        );
        await tester.tap(
          find.byWidgetPredicate((w) => w is IconButton && w.tooltip == '返回阅读'),
        );
        await until(
          tester,
          () async => find.byType(Image).evaluate().length == 1,
        );
        await tester.pumpAndSettle();
        await screenshot(capture, '${root.path}/undo-images.png');
        expect((await store.selection(book.id, 0, book.units)).text, canonical);
        expect(
          (await store.quotes(book.id)).single.text,
          canonical.substring(0, 2),
        );
        expect((await store.readStatistics(book.id)).units, 2);
        expect((await store.usageTotals()).attempts, 0);
        expect(
          (await sha256.bind(File(book.path).openRead()).first).toString(),
          digest,
        );
        expect(tester.takeException(), isNull);
        await File('${root.path}/report.json').writeAsString(
          jsonEncode({
            'verified': true,
            'syntheticOnly': true,
            'realApiRequests': 0,
            'schema': store.schemaVersion,
            'bookId': book.id,
            'source': book.path,
            'sourceSha256': digest,
            'sourceUnits': book.units,
            'canonical': canonical,
            'mergedImageWidgets': 2,
            'undoImageWidgets': 1,
            'backup': archive.path,
            'restored': restored.directory,
            'restoredUndoVerified': true,
            'actualReaderSurfaceAndDecodedImages': true,
            'partialProfileNotFullReleaseMemory': true,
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
