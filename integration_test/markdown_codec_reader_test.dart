import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/core/read_scope.dart';
import 'package:bandu_reader/core/markdown_presentation.dart';
import 'package:bandu_reader/data/migration_snapshot.dart';
import 'package:sqlite3/sqlite3.dart' as sql;
import 'package:bandu_reader/data/book_import.dart';
import 'package:bandu_reader/data/library_backup.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/main.dart';
import 'package:bandu_reader/ui/epub_surface.dart';
import 'package:bandu_reader/ui/markdown_image.dart';
import 'package:crypto/crypto.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import '../test/ai_repository_test.dart' show MemoryVault;
import '../test/helpers/picker_stub.dart';
import '../test/helpers/reveal_control.dart';
import '../test/reading_workflow_test.dart' show settleDatabase;
import 'analysis_reader_test.dart' show screenshot, until;

Future<Uint8List> _picture() async {
  final recorder = ui.PictureRecorder(), canvas = Canvas(recorder);
  canvas.drawRect(
    const Rect.fromLTWH(0, 0, 400, 160),
    Paint()..color = const Color(0xff176c55),
  );
  final painter = TextPainter(
    text: const TextSpan(
      text: 'LOCAL MARKDOWN IMAGE',
      style: TextStyle(fontSize: 25, color: Colors.white),
    ),
    textDirection: TextDirection.ltr,
  )..layout();
  painter.paint(canvas, const Offset(24, 60));
  painter.dispose();
  final picture = recorder.endRecording(),
      image = await picture.toImage(400, 160);
  try {
    return (await image.toByteData(format: ui.ImageByteFormat.png))!.buffer
        .asUint8List();
  } finally {
    image.dispose();
    picture.dispose();
  }
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  WidgetController.hitTestWarningShouldBeFatal = true;
  testWidgets(
    'native compact Markdown upgrade, canonical selection and local images',
    (tester) async {
      const output = String.fromEnvironment('BANDU_TEST_OUTPUT');
      if (output.isEmpty ||
          !Directory(output).absolute.path.toUpperCase().startsWith('R:') &&
              !Directory(output).absolute.path.toUpperCase().startsWith('D:')) {
        throw StateError('Owned D-drive diagnostic output required');
      }
      final root = await Directory(output).createTemp('markdown-v039-'),
          capture = GlobalKey();
      final originals = Directory('${root.path}/originals'),
          inputs = Directory('${root.path}/inputs');
      await inputs.create();
      var store = ReaderStore(File('${root.path}/reader.sqlite'));
      final previousPicker = FilePicker.platform;
      var requests = 0;
      tester.testTextInput.register();
      try {
        final png = await _picture(),
            imageFile = File('${inputs.path}/river.png');
        await imageFile.writeAsBytes(png);
        const first =
                '# 河岸故事\n\n银狐**等待**旅人，*原因尚不明确*。\n\n![河岸插图](river.png)\n\n`**代码保持原样**`\n',
            second = '# 补图样本\n\n旅人在岸边停下脚步。\n\n![缺失插图](missing.png)\n';
        final imported = await BookImportJob(store, originals).run(
          '原创 Markdown 样本.md',
          Stream.value(utf8.encode(first)),
          markdownDirectory: inputs,
        );
        final missing = await BookImportJob(
          store,
          originals,
        ).run('原创补图样本.md', Stream.value(utf8.encode(second)));
        expect(
          imported.status,
          BookImportStatus.imported,
          reason: imported.error,
        );
        expect(
          missing.status,
          BookImportStatus.imported,
          reason: missing.error,
        );
        final firstBook = imported.bookId!, secondBook = missing.bookId!;
        // Remove only the input image freshly generated above: reading must use
        // the collected value, and the same bytes will later be picked explicitly.
        await imageFile.delete();
        for (final entry in [(firstBook, first), (secondBook, second)]) {
          final legacy = jsonEncode(
            MarkdownPresentation().add(entry.$2, 0).toJson(),
          );
          await store.customStatement(
            'UPDATE markdown_blocks SET config=? WHERE book_id=? AND ordinal=0',
            [legacy, entry.$1],
          );
          await store.customStatement(
            'UPDATE markdown_format SET version=1 WHERE book_id=?',
            [entry.$1],
          );
        }
        await store.close();
        final old = sql.sqlite3.open('${root.path}/reader.sqlite');
        try {
          old.execute('PRAGMA user_version=22');
        } finally {
          old.close();
        }
        final legacySnapshot = await snapshotBeforeUpgrade(
          '${root.path}/reader.sqlite',
        );
        expect(legacySnapshot, isNotNull);
        store = ReaderStore(File('${root.path}/reader.sqlite'));

        await tester.pumpWidget(
          RepaintBoundary(
            key: capture,
            child: BanduApp(
              store: store,
              library: originals,
              container: root,
              vault: MemoryVault(),
              requestFactory: () {
                requests++;
                throw StateError('No AI in Markdown native diagnostics');
              },
            ),
          ),
        );
        await settleDatabase(tester);
        await revealControl(tester, find.text('原创 Markdown 样本'));
        await tester.tap(find.text('原创 Markdown 样本'));
        await until(
          tester,
          () async =>
              find.byType(MarkdownImage).evaluate().isNotEmpty &&
              find.byTooltip('更换图片').evaluate().isNotEmpty,
        );
        await settleDatabase(tester);
        await tester.pumpAndSettle();
        await screenshot(capture, '${root.path}/styled-reader.png');
        final a = first.indexOf('银狐'), b = first.indexOf('。') + 1;
        await until(
          tester,
          () async => coversRange(
            await store.readRanges(firstBook, 0, first.length),
            SourceRange(a, b),
          ),
        );
        final body = tester.state<EpubSurfaceState>(
              find.byType(EpubSurface).first,
            ),
            from = body.pointForSource(a),
            to = body.pointForSource(b);
        expect(from, isNotNull);
        expect(to, isNotNull);
        final gesture = await tester.startGesture(
          from! + const Offset(0, 8),
          kind: ui.PointerDeviceKind.mouse,
        );
        await tester.pump(const Duration(milliseconds: 40));
        await gesture.moveTo(to! + const Offset(0, 8));
        await tester.pump();
        await gesture.up();
        await tester.pumpAndSettle();
        await tester.tap(find.text('保存划线'));
        await settleDatabase(tester);
        final quote = (await store.quotes(firstBook)).single;
        expect(
          [quote.start, quote.end, quote.text],
          [a, b, first.substring(a, b)],
        );
        await screenshot(capture, '${root.path}/canonical-selection.png');
        await tester.tap(find.byTooltip('返回书架'));
        await settleDatabase(tester);
        await tester.pumpAndSettle();
        await revealControl(tester, find.text('原创补图样本'));
        await tester.tap(find.text('原创补图样本'));
        await until(
          tester,
          () async => find.text('选择本地图片').evaluate().isNotEmpty,
        );
        await settleDatabase(tester);
        await screenshot(capture, '${root.path}/missing-image.png');
        final picker = FixturePicker([
          PlatformFile(
            name: 'supplied.png',
            size: png.length,
            readStream: Stream.value(png),
          ),
        ]);
        FilePicker.platform = picker;
        await tester.tap(find.text('选择本地图片'));
        await until(
          tester,
          () async => find.byTooltip('更换图片').evaluate().isNotEmpty,
        );
        await settleDatabase(tester);
        await tester.pumpAndSettle();
        expect(picker.withDataSeen, isFalse);
        expect(picker.readStreamSeen, isTrue);
        final supplied = await store
            .markdownAssetAccess(secondBook)
            .load('missing.png');
        expect(supplied.bytes, png);
        await screenshot(capture, '${root.path}/supplied-image.png');
        expect((await store.selection(firstBook, 0, first.length)).text, first);
        expect(
          (await store.selection(secondBook, 0, second.length)).text,
          second,
        );
        final ai = AiRepository(store);
        expect((await ai.settings(firstBook)).strict, isTrue);
        expect((await ai.settings(secondBook)).strict, isTrue);
        expect(requests, 0);
        expect((await store.usageTotals()).attempts, 0);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
        final service = LibraryBackup(store, root, root),
            archive = await service.create(Directory('${root.path}/backup'));
        final preview = await service.inspect(archive);
        final restored = ReaderStore(
          File('${preview.directory}/reader.sqlite'),
        );
        try {
          expect(
            (await restored.markdownAssetAccess(firstBook).load('river.png'))
                .bytes,
            png,
          );
          expect(
            (await restored.markdownAssetAccess(secondBook).load('missing.png'))
                .bytes,
            png,
          );
          expect((await restored.quotes(firstBook)).single.text, quote.text);
        } finally {
          await restored.close();
        }
        final books = await store.books();
        expect(
          (await store
                  .customSelect(
                    'SELECT COUNT(*) n FROM markdown_format WHERE version=2',
                  )
                  .getSingle())
              .read<int>('n'),
          2,
        );
        await File('${root.path}/result.json').writeAsString(
          jsonEncode({
            'version': '0.39.0',
            'schema': store.schemaVersion,
            'legacySnapshot': legacySnapshot,
            'legacyIndexesCompacted': true,
            'syntheticOnly': true,
            'realApiRequests': requests,
            'sourceImageRemovedBeforeReading': true,
            'explicitPickerVerified': true,
            'strictPreserved': true,
            'selectedSource': [firstBook, a, b, quote.text],
            'imageSha256': sha256.convert(png).toString(),
            'imageBytes': png.length,
            'books': [
              for (final book in books)
                {
                  'id': book.id,
                  'units': book.units,
                  'managedSource': book.path,
                  'canonicalSha256Utf8': sha256
                      .convert(
                        utf8.encode(
                          (await store.selection(book.id, 0, book.units)).text,
                        ),
                      )
                      .toString(),
                },
            ],
            'backup': archive.path,
            'restoredDirectory': preview.directory,
          }),
        );
        expect(tester.takeException(), isNull);
      } catch (error, stack) {
        if (capture.currentContext != null) {
          await screenshot(capture, '${root.path}/error.png');
        }
        await File('${root.path}/error.txt').writeAsString('$error\n$stack');
        rethrow;
      } finally {
        FilePicker.platform = previousPicker;
        tester.testTextInput.unregister();
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
        await store.close();
      }
    },
  );
}
