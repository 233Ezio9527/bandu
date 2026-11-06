import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/data/book_import.dart';
import 'package:bandu_reader/data/import_review.dart';
import 'package:bandu_reader/data/pdf_import_validation.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pdf/widgets.dart' as pw;
import 'package:pdfrx/pdfrx.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final native = Platform.environment['PDFIUM_PATH'];
  group(
    'actual native PDF import preflight',
    () {
      late Directory root, originals;
      late ReaderStore store;
      setUp(() async {
        root = await Directory.systemTemp.createTemp(
          'bandu-pdf-preflight-native-',
        );
        originals = Directory('${root.path}/originals');
        store = ReaderStore(File('${root.path}/reader.sqlite'));
        Pdfrx.cacheDirectoryPath = root.path;
        await pdfrxInitialize(tmpPath: root.path);
      });
      tearDown(() async {
        await store.close();
        if (!root.path
            .split(Platform.pathSeparator)
            .last
            .startsWith('bandu-pdf-preflight-native-')) {
          throw StateError('Unexpected fixture root');
        }
        await root.delete(recursive: true);
      });
      for (final name in ['damaged', 'password-required', 'zero-pages']) {
        test(
          '$name is rejected in direct batch settings before canonical publication',
          () async {
            final bytes = name == 'damaged'
                ? utf8.encode('%PDF-1.7\ninvalid synthetic PDF')
                : await File('test/fixtures/pdf/$name.pdf').readAsBytes();
            final result = await BookImportJob(store, originals).run(
              '$name.pdf',
              Stream.value(bytes),
              settings: const ImportReviewSettings(reviewEachFile: false),
            );
            expect(result.status, BookImportStatus.failed);
            expect(result.bookId, isNull);
            expect(
              result.error,
              contains(
                name == 'password-required'
                    ? '需要密码'
                    : name == 'zero-pages'
                    ? '没有可阅读'
                    : '已损坏',
              ),
            );
            expect(await store.books(), isEmpty);
            expect(await originals.list().toList(), isEmpty);
            expect((await store.usageTotals()).attempts, 0);
          },
        );
      }
      test('scanned image PDF imports without extraction, indexing, rendering or OCR', () async {
        final pdf = pw.Document();
        pdf.addPage(
          pw.Page(
            build: (_) => pw.Image(
              pw.MemoryImage(
                File('test/fixtures/comics/page1.png').readAsBytesSync(),
              ),
            ),
          ),
        );
        final bytes = await pdf.save();
        final result = await BookImportJob(store, originals).run(
          'scan.pdf',
          Stream.value(bytes),
          settings: const ImportReviewSettings(
            reviewEachFile: false,
            contentType: 'comic',
          ),
        );
        expect(result.status, BookImportStatus.imported, reason: result.error);
        final book = (await store.books()).single;
        expect(book.kind, 'pdf');
        expect(book.state, 'ready');
        expect(book.units, 0);
        expect(await store.pdfIndexState(book.id), isNull);
        expect(
          sha256.convert(await File(book.path).readAsBytes()),
          sha256.convert(bytes),
        );
        expect(await const PdfImportValidator().validate(File(book.path)), 1);
        // A fresh exclusive rename/delete proves the preflight document released
        // its native file handle before the caller regained control.
        final renamed = await File(book.path).rename('${book.path}.released');
        await renamed.delete();
        expect((await store.usageTotals()).attempts, 0);
      });
    },
    skip: native == null || !File(native).existsSync()
        ? 'Set PDFIUM_PATH to the pinned local DLL for actual native tests.'
        : false,
  );
}
