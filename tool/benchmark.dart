import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/core/ingest_worker.dart';
import 'package:bandu_reader/core/text_encoding.dart';
import 'package:bandu_reader/data/reader_store.dart';

/// Run each measurement in a fresh process. This measures the actual SQLite
/// pipeline, not a preloaded string or the Flutter GUI/GPU.
Future<void> main(List<String> args) async {
  if (args.length < 2) {
    stderr.writeln(
      'Usage: dart run tool/benchmark.dart generate PATH units | measure PATH [utf8|utf16le|utf16be|gbk]',
    );
    exitCode = 64;
    return;
  }
  final file = File(args[1]);
  if (args[0] == 'generate') {
    final wanted = int.parse(args[2]);
    await file.parent.create(recursive: true);
    final output = file.openWrite();
    const paragraph =
        '清晨的雾还没有散去，林舟沿着河岸走向那座旧桥。\n'
        '她停下脚步，问道：“昨天留下的线索，你还记得吗？”👩🏽‍🚀\n'
        '桥下只有水声。那封信上的名字，似乎和很久以前的故事有关。\n\n';
    var units = 0;
    while (units < wanted) {
      final batch = StringBuffer();
      for (var i = 0; i < 100 && units < wanted; i++) {
        batch.write(paragraph);
        units += paragraph.length;
      }
      output.write(batch);
      await output.flush();
    }
    await output.close();
    stdout.writeln(
      jsonEncode({
        'file': file.path,
        'units': units,
        'bytes': await file.length(),
      }),
    );
    return;
  }
  if (args[0] != 'measure') throw ArgumentError('Unknown mode');
  final encoding = args.length > 2
      ? TextEncoding.values.byName(args[2])
      : TextEncoding.utf8;
  final root = await Directory.systemTemp.createTemp('bandu-benchmark-');
  final databaseFile = File('${root.path}/reader.sqlite');
  final store = ReaderStore(databaseFile);
  final baseline = ProcessInfo.currentRss;
  var peak = baseline;
  var heartbeat = 0;
  final timer = Timer.periodic(const Duration(milliseconds: 20), (_) {
    heartbeat++;
    if (ProcessInfo.currentRss > peak) peak = ProcessInfo.currentRss;
  });
  final watch = Stopwatch()..start();
  final book = await store.addBook('benchmark', file.path);
  var writes = 0;
  var chapterCount = 0;
  final result = await IngestJob().run(
    file.path,
    (blocks) async {
      if (blocks.length > 32) throw StateError('Unbounded import batch');
      writes++;
      await store.addBlocks(book, blocks);
    },
    (_) {},
    encoding: encoding,
    onChapters: (chapters) async {
      chapterCount = chapters.length;
      await store.addChapters(book, chapters);
    },
    onPresentation: file.path.toLowerCase().endsWith('.epub')
        ? (runs) => store.addPresentation(book, runs)
        : null,
  );
  if (file.path.toLowerCase().endsWith('.epub')) {
    await store.finishPresentation(book);
  }
  await store.setState(book, 'ready');
  final importMs = watch.elapsedMilliseconds;
  var loadedPeak = 0;
  var roundTrips = 0;
  final latencies = <int>[];
  final soakWatch = Stopwatch()..start();
  // Reopen first/middle/last windows repeatedly; do not retain previous strings.
  for (var cycle = 0; cycle < 30; cycle++) {
    for (final position in [
      0,
      result.blocks ~/ 2,
      (result.blocks - 4).clamp(0, result.blocks),
    ]) {
      final query = Stopwatch()..start();
      final window = await store.window(book, position);
      latencies.add(query.elapsedMicroseconds);
      loadedPeak = loadedPeak > window.text.length
          ? loadedPeak
          : window.text.length;
      if (window.blocks.length > 4) {
        throw StateError('Unbounded reading window');
      }
      final selection = window.select(0, window.text.length);
      if (selection.end - selection.start != window.text.length) {
        throw StateError('Bad anchor');
      }
      roundTrips++;
    }
  }
  latencies.sort();
  final diskBytes = await databaseFile.length();
  await store.close();
  timer.cancel();
  stdout.writeln(
    jsonEncode({
      'measurement': 'Dart native SQLite ingest and bounded window queries; excludes Flutter rendering',
      'runtime': Platform.version,
      'encoding': encoding.name,
      'fileBytes': await file.length(),
      'utf16Units': result.units,
      'blocks': result.blocks,
      'transactions': writes,
      'chapters': chapterCount,
      'importMs': importMs,
      'dbBytesBeforeClose': diskBytes,
      'baselineRssMiB': baseline / 1048576,
      'sampledPeakRssMiB': peak / 1048576,
      'osPeakRssMiB': ProcessInfo.maxRss / 1048576,
      'endRssMiB': ProcessInfo.currentRss / 1048576,
      'maxWindowUnits': loadedPeak,
      'windowQueries': roundTrips,
      'queryP95Ms': latencies[(latencies.length * .95).floor()] / 1000,
      'queryMaxMs': latencies.last / 1000,
      'queryLoopMs': soakWatch.elapsedMilliseconds,
      'timerHeartbeats': heartbeat,
    }),
  );
  // Leave this single, explicitly reported scratch directory for inspection.
  stderr.writeln('Benchmark database: ${root.path}');
}
