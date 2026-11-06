import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/analysis/estimate.dart';
import 'package:bandu_reader/analysis/source_packets.dart';
import 'package:bandu_reader/data/reader_store.dart';

/// Only accepts a separately prepared synthetic database copy, never a real
/// user library or an existing, immutable pressure-test evidence directory.
Future<void> main(List<String> args) async {
  if (args.length != 1) {
    throw ArgumentError('Expected a synthetic analysis fixture');
  }
  final root = Directory(args.single).absolute;
  final marker = jsonDecode(
    await File('${root.path}/analysis-probe-input.json').readAsString(),
  ) as Map;
  if (marker['synthetic'] != true ||
      marker['purpose'] != 'analysis-estimate-v025' ||
      marker['realRequests'] != 0) {
    throw StateError('Explicit synthetic analysis fixture required');
  }
  final output = File('${root.path}/analysis-estimate-report.json');
  if (await output.exists()) {
    throw StateError('Use a fresh fixture for each run');
  }
  final store = ReaderStore(File('${root.path}/reader.sqlite'));
  final clock = Stopwatch()..start();
  try {
    final estimate = await AnalysisEstimator(AnalysisSources(store)).estimate(
      1,
      AnalysisScan(),
      onProgress: (done, total) {
        if (done % (2048 * 1024) == 0) stdout.writeln('$done/$total');
      },
    );
    if (estimate.rawUnits != marker['expectedUnits'] ||
        (await store.usageTotals()).attempts != marker['usageRecords']) {
      throw StateError('Synthetic source or no-request invariant failed');
    }
    await output.writeAsString(
      const JsonEncoder.withIndent('  ').convert({
        'verified': true,
        'mode': 'Dart CLI preparation, not complete Flutter app or Android PSS',
        'elapsedMs': clock.elapsedMilliseconds,
        'peakRssMiB': ProcessInfo.maxRss / 1048576,
        'realRequests': 0,
        'estimate': estimate.toJson(),
      }),
    );
    stdout.writeln(
      'Prepared ${estimate.rawUnits} source units, ${estimate.requests} estimated requests in ${clock.elapsedMilliseconds}ms; no AI called.',
    );
  } finally {
    await store.close();
  }
}
