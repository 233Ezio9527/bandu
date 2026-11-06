// Synthetic-only native cache diagnosis. This does not open the application DB.
import 'dart:convert';
import 'dart:io';

import 'package:pdfrx_engine/pdfrx_engine.dart';

import 'package:bandu_reader/data/pdf_engine_input.dart';

Future<void> main(List<String> args) async {
  if (args.length != 5 || !['dimensions', 'text', 'batch'].contains(args[3])) {
    throw ArgumentError(
      'synthetic PDF, PDFium DLL, cache directory, mode, output required',
    );
  }
  final path = File(args[0]).absolute.path;
  if (!path.contains('pdf-v019-full') || !path.endsWith('pressure-1000.pdf')) {
    throw ArgumentError(
      'Only the owned 1000-page pressure fixture is accepted',
    );
  }
  Pdfrx.pdfiumModulePath = File(args[1]).absolute.path;
  await pdfrxInitialize(
    tmpPath: (await Directory(args[2]).create(recursive: true)).absolute.path,
  );
  final watch = Stopwatch()..start(), phases = <Map<String, Object>>[];
  void sample(String phase) {
    final value = {
      'name': phase,
      'ms': watch.elapsedMilliseconds,
      'rssMiB': ProcessInfo.currentRss / 1048576,
      'peakRssMiB': ProcessInfo.maxRss / 1048576,
    };
    phases.add(value);
    stdout.writeln(jsonEncode(value));
  }

  PdfDocument? doc;
  var units = 0;
  try {
    sample('before-open');
    for (var page = 0; page < 1000; page++) {
      if (doc == null || args[3] == 'batch' && page % 64 == 0) {
        await doc?.dispose();
        doc = await PdfDocument.openFile(path, useProgressiveLoading: true);
      }
      if (args[3] == 'dimensions') {
        if (!doc.pages[page].isLoaded) {
          await doc.loadPagesProgressively<void>(
            startPageNumber: page + 1,
            loadUnitDuration: Duration.zero,
            onPageLoadProgress: (_, total, data) => !doc!.pages[page].isLoaded,
          );
        }
      } else {
        units += (await PdfDocumentIndexInput(doc).load(page)).text.length;
      }
      if ((page + 1) % 100 == 0) sample('page-${page + 1}');
    }
  } finally {
    await doc?.dispose();
  }
  sample('closed');
  await Future<void>.delayed(const Duration(seconds: 2));
  sample('closed-idle');
  await File(args[4]).writeAsString(
    const JsonEncoder.withIndent('  ').convert({
      'synthetic': true,
      'mode': args[3],
      'units': units,
      'phases': phases,
      'forcedGc': false,
    }),
  );
  exit(0);
}
