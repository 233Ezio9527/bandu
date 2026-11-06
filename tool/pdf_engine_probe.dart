// Development-only synthetic text/geometry probe; never opens the user's library.
import 'dart:convert';
import 'dart:io';

import 'package:pdfrx_engine/pdfrx_engine.dart';

import 'package:bandu_reader/data/pdf_engine_input.dart';

Future<void> main(List<String> args) async {
  if (args.length != 4 && !(args.length == 5 && args.last == '--progressive')) {
    throw ArgumentError(
      'input PDF, PDFium module, cache directory, output JSON required',
    );
  }
  Pdfrx.pdfiumModulePath = File(args[1]).absolute.path;
  await pdfrxInitialize(tmpPath: Directory(args[2]).absolute.path);
  final progressive = args.length == 5;
  final doc = await PdfDocument.openFile(
    File(args[0]).absolute.path,
    useProgressiveLoading: progressive,
  );
  final input = PdfDocumentIndexInput(doc);
  final initiallyLoaded = doc.pages.where((p) => p.isLoaded).length;
  final pages = <Map<String, Object?>>[];
  try {
    if (doc.pages.length != 8) {
      throw StateError('Only the owned 8-page synthetic fixture is accepted');
    }
    for (var ordinal = 0; ordinal < doc.pages.length; ordinal++) {
      final extracted = await input.load(ordinal);
      final page = doc.pages[ordinal];
      final raw = await page.loadText();
      PdfPageText? structured;
      String? error;
      try {
        structured = await page.loadStructuredText();
      } catch (e) {
        error = '$e';
      }
      pages.add({
        'page': page.pageNumber,
        'width': page.width,
        'height': page.height,
        'rawUtf16Units': raw?.fullText.length,
        'rawScalars': raw?.fullText.runes.length,
        'rawRectangles': raw?.charRects.length,
        'rawText': raw?.fullText,
        'structuredUtf16Units': structured?.fullText.length,
        'structuredRectangles': structured?.charRects.length,
        'structuredText': structured?.fullText,
        'structuredError': error,
        'adapterMatchesStructured': extracted.text == structured?.fullText,
      });
    }
  } finally {
    await doc.dispose();
  }
  await File(args[3]).writeAsString(
    const JsonEncoder.withIndent('  ').convert({
      'synthetic': true,
      'progressive': progressive,
      'initiallyLoaded': initiallyLoaded,
      'pages': pages,
    }),
  );
  for (final p in pages) {
    stdout.writeln(
      'page ${p['page']}: UTF16 ${p['rawUtf16Units']} / scalars ${p['rawScalars']} / boxes ${p['rawRectangles']}, structured error ${p['structuredError']}',
    );
  }
  exit(0);
}
