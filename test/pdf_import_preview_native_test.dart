import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/core/text_filter_policy.dart';
import 'package:bandu_reader/data/import_review.dart';
import 'package:bandu_reader/data/pdf_engine_input.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pdf/pdf.dart' show PdfPageFormat;
import 'package:pdf/widgets.dart' as pw;
import 'package:pdfrx/pdfrx.dart';

/// A real PDF with an explicit UTF-16 ToUnicode map, including an astral rune.
List<int> unicodePdf() {
  const cmap =
      '/CIDInit /ProcSet findresource begin\n12 dict begin\nbegincmap\n'
      '/CIDSystemInfo << /Registry (Adobe) /Ordering (UCS) /Supplement 0 >> def\n'
      '/CMapName /BanduUnicode def /CMapType 2 def\n'
      '1 begincodespacerange <00> <FF> endcodespacerange\n'
      '3 beginbfchar <01> <0041> <02> <D83EDD8A> <03> <0042> endbfchar\n'
      'endcmap CMapName currentdict /CMap defineresource pop end end\n';
  const stream = 'BT /F1 20 Tf 20 200 Td <010203> Tj ET\n';
  final objects = [
    '<< /Type /Catalog /Pages 2 0 R >>',
    '<< /Type /Pages /Kids [3 0 R] /Count 1 >>',
    '<< /Type /Page /Parent 2 0 R /MediaBox [0 0 300 300] /Resources << /Font << /F1 4 0 R >> >> /Contents 5 0 R >>',
    '<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /ToUnicode 6 0 R >>',
    '<< /Length ${stream.length} >>\nstream\n${stream}endstream',
    '<< /Length ${cmap.length} >>\nstream\n${cmap}endstream',
  ];
  return encodePdfObjects(objects);
}

List<int> encodePdfObjects(List<String> objects) {
  final output = StringBuffer('%PDF-1.7\n');
  final offsets = <int>[0];
  for (var i = 0; i < objects.length; i++) {
    offsets.add(output.length);
    output.write('${i + 1} 0 obj\n${objects[i]}\nendobj\n');
  }
  final xref = output.length;
  output.write('xref\n0 ${offsets.length}\n0000000000 65535 f \n');
  for (final offset in offsets.skip(1)) {
    output.write('${offset.toString().padLeft(10, '0')} 00000 n \n');
  }
  output.write(
    'trailer << /Size ${offsets.length} /Root 1 0 R >>\nstartxref\n$xref\n%%EOF\n',
  );
  return latin1.encode(output.toString());
}

List<int> linesPdf(List<String> lines, {int fontSize = 8, int lineStep = 12}) {
  final stream = StringBuffer('BT /F1 $fontSize Tf 20 199000 Td\n');
  for (var i = 0; i < lines.length; i++) {
    if (i > 0) stream.write('0 -$lineStep Td ');
    stream.write('(${lines[i]}) Tj\n');
  }
  stream.write('ET\n');
  return encodePdfObjects([
    '<< /Type /Catalog /Pages 2 0 R >>',
    '<< /Type /Pages /Kids [3 0 R] /Count 1 >>',
    '<< /Type /Page /Parent 2 0 R /MediaBox [0 0 1000 200000] /Resources << /Font << /F1 4 0 R >> >> /Contents 5 0 R >>',
    '<< /Type /Font /Subtype /Type1 /BaseFont /Courier >>',
    '<< /Length ${stream.length} >>\nstream\n${stream}endstream',
  ]);
}

class PreviewPage extends PdfPage {
  @override
  int get pageNumber => 1;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('canonical vertical LF boundary matches full formatter with bounded layout context', () async {
    const full = 'A\nB\nC\nD\n';
    final rectangles = [
      for (var i = 0; i < full.length; i++)
        PdfRect(10, 100 - i * 10, 20, 90 - i * 10),
    ];
    final page = PreviewPage();
    final canonical = (await PdfTextFormatter.loadStructuredText(
      page,
      pageNumberOverride: 1,
      rawTextOverride: PdfPageRawText(full, rectangles),
    )).fullText;
    final withoutContext = (await PdfTextFormatter.loadStructuredText(
      page,
      pageNumberOverride: 1,
      rawTextOverride: PdfPageRawText(
        full.substring(0, 3),
        rectangles.take(3).toList(),
      ),
    )).fullText;
    expect(canonical, startsWith('ABCD'));
    expect(withoutContext, 'A\nB');
    final bounded = PdfPageTextPreview(
      PdfPageRawText(full.substring(0, 7), rectangles.take(7).toList()),
      full.length,
      true,
      List.generate(7, (i) => i),
    );
    final formatted = (await PdfTextFormatter.loadStructuredText(
      page,
      pageNumberOverride: 1,
      rawTextOverride: bounded.raw,
    )).fullText;
    final stable = stablePdfPreviewPrefix(bounded, formatted);
    expect(stable, 'AB');
    expect(stable, canonical.substring(0, stable.length));
  });
  final native = Platform.environment['PDFIUM_PATH'];
  group(
    'real PDFium bounded import preview',
    () {
      late Directory temp;
      late File original;
      setUpAll(() async {
        temp = await Directory.systemTemp.createTemp(
          'bandu-pdf-preview-native-',
        );
        Pdfrx.cacheDirectoryPath = temp.path;
        await pdfrxInitialize(tmpPath: temp.path);
        final pdf = pw.Document(creator: 'Bandu bounded preview fixture');
        pdf.addPage(
          pw.Page(
            pageFormat: const PdfPageFormat(1000, 10000),
            build: (_) => pw.Column(
              children: [
                pw.Text('ADVERTISEMENT first body'),
                for (var i = 0; i < 100; i++)
                  pw.Text(
                    'line $i: preserved source coordinates and ordinary content',
                  ),
              ],
            ),
          ),
        );
        pdf.addPage(
          pw.Page(
            build: (_) => pw.Text('Second page must not enter preview text'),
          ),
        );
        original = await File('${temp.path}/fixture.pdf')
            .writeAsBytes(await pdf.save());
      });
      tearDownAll(() async {
        if (!temp.path
            .split(Platform.pathSeparator)
            .last
            .startsWith('bandu-pdf-preview-native-')) {
          throw StateError('Unexpected owned native fixture root');
        }
        await temp.delete(recursive: true);
      });

      test('native prefix limits text and rectangle queries while full extraction remains available', () async {
        final document = await PdfDocument.openFile(original.path);
        try {
          final page = document.pages.first;
          final prefix = (await page.loadTextPreview(maxUnits: 32))!;
          expect(prefix.totalCharacters, greaterThan(1000));
          expect(prefix.truncated, isTrue);
          expect(prefix.raw.fullText.length, lessThanOrEqualTo(32));
          expect(prefix.raw.charRects.length, prefix.raw.fullText.length);
          expect(
            prefix.sourceCharacterIndices.length,
            prefix.raw.fullText.length,
          );
          expect(prefix.raw.fullText, startsWith('ADVERTISEMENT'));
          final complete = await page.loadText();
          expect(complete!.fullText.length, greaterThan(1000));
          expect(
            prefix.raw.fullText,
            complete.fullText.substring(0, prefix.raw.fullText.length),
          );
          expect(
            prefix.raw.charRects,
            complete.charRects.take(prefix.raw.charRects.length).toList(),
          );
          final formatted = await PdfTextFormatter.loadStructuredText(
            page,
            pageNumberOverride: 1,
            rawTextOverride: prefix.raw,
          );
          expect(formatted.fullText, startsWith('ADVERTISEMENT'));
          final normal = await page.loadStructuredText();
          expect(
            normal.fullText.length,
            greaterThan(formatted.fullText.length),
          );
          await expectLater(
            page.loadTextPreview(maxUnits: 0),
            throwsArgumentError,
          );
          await expectLater(
            page.loadTextPreview(maxUnits: 32769),
            throwsArgumentError,
          );
          await expectLater(
            page.loadTextPreview(contextUnits: -1),
            throwsArgumentError,
          );
          await expectLater(
            page.loadTextPreview(contextUnits: 32769),
            throwsArgumentError,
          );
        } finally {
          await document.dispose();
        }
      });

      test('actual PDF import review renders only a small first page and filters its available text', () async {
        final review = await ImportReviewJob().inspect(
          original,
          'fixture.pdf',
          const ImportReviewSettings(
            filterRules: [TextFilterRule('ADVERTISEMENT')],
          ),
        );
        expect(review.kind, 'pdf');
        expect(review.totalEntries, 2);
        expect(review.entries.length, 2);
        expect(review.rawText, contains('ADVERTISEMENT'));
        expect(review.filteredText, isNot(contains('ADVERTISEMENT')));
        expect(review.filteredText, contains('first body'));
        expect(review.rawText, isNot(contains('Second page')));
        expect(review.rawText.length, lessThanOrEqualTo(importPreviewUnits));
        expect(review.firstPagePng, isNotNull);
        expect(review.firstPagePng!.length, greaterThan(100));
        expect(review.resolvedContentType, 'novel');
        expect(review.totalUnits, isNull);
      });
      test('native prefix keeps an astral character whole at every UTF-16 boundary', () async {
        final file = await File('${temp.path}/unicode.pdf')
            .writeAsBytes(unicodePdf());
        final document = await PdfDocument.openFile(file.path);
        try {
          final page = document.pages.first;
          for (final limit in [1, 2, 3, 4]) {
            final prefix = (await page.loadTextPreview(maxUnits: limit))!;
            expect(
              prefix.raw.fullText,
              limit < 3
                  ? 'A'
                  : limit == 3
                  ? 'A🦊'
                  : 'A🦊B',
            );
            expect(prefix.raw.charRects.length, prefix.raw.fullText.length);
            expect(
              prefix.sourceCharacterIndices.length,
              prefix.raw.fullText.length,
            );
            expect(
              prefix.sourceCharacterIndices,
              orderedEquals([...prefix.sourceCharacterIndices]..sort()),
            );
            expect(
              prefix.sourceCharacterIndices.last,
              lessThan(prefix.totalCharacters),
            );
            expect(prefix.raw.fullText.length, lessThanOrEqualTo(limit));
          }
          final full = (await page.loadText())!;
          expect(full.fullText, 'A🦊B');
          expect(full.charRects.length, full.fullText.length);
          final structured = await page.loadStructuredText();
          expect(structured.fullText, 'A🦊B');
          expect(structured.charRects.length, structured.fullText.length);
          final indexed = await PdfDocumentIndexInput(document).load(0);
          expect(indexed.text, 'A🦊B');
        } finally {
          await document.dispose();
        }
      });

      test('native vertical text at cutoff matches the complete canonical formatter', () async {
        final file = await File('${temp.path}/vertical.pdf').writeAsBytes(
          linesPdf(
            [for (var i = 0; i < 40000; i++) String.fromCharCode(65 + i % 4)],
            fontSize: 2,
            lineStep: 4,
          ),
        );
        final document = await PdfDocument.openFile(file.path);
        late String complete;
        try {
          final raw = (await document.pages.first.loadText())!;
          expect(raw.fullText.length, greaterThan(32768));
          complete = (await document.pages.first.loadStructuredText()).fullText;
          expect(complete, startsWith('ABCDABCD'));
          expect(complete.length, lessThanOrEqualTo(raw.fullText.length));
        } finally {
          await document.dispose();
        }
        final preview = await ImportReviewJob().inspect(
          file,
          'vertical.pdf',
          const ImportReviewSettings(),
        );
        expect(preview.previewTruncated, true);
        expect(preview.rawText, isNotEmpty);
        expect(preview.rawText, complete.substring(0, preview.rawText.length));
        expect(preview.filteredText, preview.rawText);
      });

      test('literal crossing the visible PDF boundary uses bounded canonical layout context', () async {
        final file = await File('${temp.path}/boundary.pdf')
            .writeAsBytes(linesPdf([for (var i = 0; i < 1500; i++) 'x' * 80]));
        const probeSettings = ImportReviewSettings(
          filterRules: [TextFilterRule('ABCDEF', ignoreWhitespace: false)],
        );
        final probe = await ImportReviewJob().inspect(
          file,
          'boundary.pdf',
          probeSettings,
        );
        expect(probe.previewTruncated, true);
        final cut = probe.rawText.length;
        expect(cut, greaterThan(30000));
        final document = await PdfDocument.openFile(file.path);
        late String complete;
        try {
          complete = (await document.pages.first.loadStructuredText()).fullText;
        } finally {
          await document.dispose();
        }
        final old = complete.substring(cut - 2, cut + 4);
        var letter = 65;
        final marker = String.fromCharCodes([
          for (final unit in old.codeUnits) unit == 10 ? unit : letter++,
        ]);
        final updated = complete.replaceRange(cut - 2, cut + 4, marker);
        await file.writeAsBytes(linesPdf(updated.trimRight().split('\n')));
        final rule = TextFilterRule(marker, ignoreWhitespace: false);
        final review = await ImportReviewJob().inspect(
          file,
          'boundary.pdf',
          ImportReviewSettings(filterRules: [rule]),
        );
        expect(review.rawText.length, cut);
        expect(review.rawText, updated.substring(0, cut));
        final expected = removeHidden(
          review.rawText,
          0,
          TextFilterPolicy([rule]).hidden(updated),
        );
        expect(review.filteredText, expected);
        expect(review.filteredText.length, cut - 2);
        final boundedDocument = await PdfDocument.openFile(file.path);
        try {
          final bounded = (await boundedDocument.pages.first.loadTextPreview(
            contextUnits: 32768,
          ))!;
          expect(bounded.truncated, true);
          expect(bounded.raw.fullText.length, lessThanOrEqualTo(65536));
          expect(bounded.raw.charRects.length, bounded.raw.fullText.length);
          expect(
            bounded.sourceCharacterIndices.length,
            bounded.raw.fullText.length,
          );
          expect(
            bounded.totalCharacters,
            greaterThan(bounded.raw.charRects.length),
          );
        } finally {
          await boundedDocument.dispose();
        }
      });
    },
    skip: native == null || !File(native).existsSync()
        ? 'Set PDFIUM_PATH to a pinned local PDFium DLL for the real native fixture.'
        : false,
  );
}
