// Verify native page proxies without copying, rewriting or saving the source PDF.
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:pdfrx_engine/pdfrx_engine.dart';

Future<void> main(List<String> args) async {
  if (args.length != 4) {
    throw ArgumentError('Owned PDF, PDFium DLL, cache, output required');
  }
  final path = File(args[0]);
  Pdfrx.pdfiumModulePath = File(args[1]).absolute.path;
  await pdfrxInitialize(
    tmpPath: (await Directory(args[2]).create(recursive: true)).absolute.path,
  );
  final before = sha256.convert(await path.readAsBytes()).toString();
  final source = await PdfDocument.openFile(path.absolute.path);
  final view = await PdfDocument.createNew(
    sourceName: 'owned-single-page-probe',
  );
  final results = <Map<String, Object>>[];
  try {
    if (source.pages.length != 8) {
      throw ArgumentError('Only owned eight-page fixture accepted');
    }
    for (final ordinal in [0, 3, 4, 7, 1]) {
      view.pages = [source.pages[ordinal]];
      if (view.pages.length != 1 || source.pages.length != 8) {
        throw StateError('Page list was mutated');
      }
      final original = await source.pages[ordinal].loadStructuredText();
      final shown = await view.pages.single.loadStructuredText();
      if (original.fullText != shown.fullText ||
          shown.pageNumber != 1 ||
          original.charRects.length != shown.charRects.length) {
        throw StateError('Text proxy changed canonical content');
      }
      final a = (await source.pages[ordinal].render(
        width: 180,
        height: 260,
        fullWidth: 180,
        fullHeight: 260,
      ))!;
      final b = (await view.pages.single.render(
        width: 180,
        height: 260,
        fullWidth: 180,
        fullHeight: 260,
      ))!;
      try {
        if (sha256.convert(a.pixels).toString() !=
            sha256.convert(b.pixels).toString()) {
          throw StateError('Proxy render changed pixels');
        }
        results.add({
          'sourceOrdinal': ordinal,
          'viewPage': shown.pageNumber,
          'textUnits': shown.fullText.length,
          'pixelSha256': sha256.convert(b.pixels).toString(),
        });
      } finally {
        a.dispose();
        b.dispose();
      }
    }
  } finally {
    await view.dispose();
  }
  // Disposing the presentation document must not dispose the original owner.
  if ((await source.pages[7].loadStructuredText()).fullText.isEmpty) {
    throw StateError('Source owner was disposed');
  }
  await source.dispose();
  final after = sha256.convert(await path.readAsBytes()).toString();
  if (before != after) throw StateError('Original file changed');
  await File(args[3]).writeAsString(
    const JsonEncoder.withIndent('  ').convert({
      'verified': true,
      'sourceUnchanged': true,
      'sourceSha256': before,
      'cases': results,
      'note': 'Native engine proof; Flutter single-page UI and source-coordinate mapping still need integration tests.',
    }),
  );
  stdout.writeln(
    'Single-page proxies preserve text, pixels and source owner for ${results.length} cases',
  );
  exit(0);
}
