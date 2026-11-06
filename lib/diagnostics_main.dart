import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';

import 'core/ingest_worker.dart';
import 'core/text_blocks.dart';
import 'core/epub_source.dart';
import 'data/reader_store.dart';
import 'ui/continuous_reader.dart';
import 'ui/epub_surface.dart';

/// A separate, reproducible release-mode GUI harness. No developer controls
/// are added to the user's reading workflow and no remote AI is invoked.
void main(List<String> arguments) {
  WidgetsFlutterBinding.ensureInitialized();
  PaintingBinding.instance.imageCache.maximumSizeBytes = 32 * 1024 * 1024;
  final fixture = arguments
      .firstWhere(
        (v) => v.startsWith('--fixture='),
        orElse: () => '--fixture=samples/generated/novel-20m.txt',
      )
      .substring(10);
  final output = arguments
      .firstWhere(
        (v) => v.startsWith('--output='),
        orElse: () => '--output=artifacts/gui',
      )
      .substring(9);
  final windowBlocks = int.parse(
    arguments
        .firstWhere(
          (v) => v.startsWith('--blocks='),
          orElse: () => '--blocks=$defaultReadingWindowBlocks',
        )
        .substring(9),
  );
  if (windowBlocks < 1 || windowBlocks > 8) {
    throw ArgumentError('blocks must be 1–8');
  }
  runApp(
    MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        colorSchemeSeed: const Color(0xff376756),
        useMaterial3: true,
      ),
      home: DiagnosticReader(
        fixture: fixture,
        output: output,
        windowBlocks: windowBlocks,
      ),
    ),
  );
}

class DiagnosticReader extends StatefulWidget {
  const DiagnosticReader({
    super.key,
    required this.fixture,
    required this.output,
    required this.windowBlocks,
  });
  final String fixture;
  final String output;
  final int windowBlocks;
  @override
  State<DiagnosticReader> createState() => _DiagnosticReaderState();
}

class _DiagnosticReaderState extends State<DiagnosticReader> {
  final _capture = GlobalKey();
  ReadingWindow? _window;
  ReaderStore? _store;
  int _totalUnits = 0, _totalBlocks = 0, _revision = 0;
  String? _readerError;
  String _status = '准备读取测试样本';
  final _frames = <ui.FrameTiming>[];

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => unawaited(_run()));
  }

  void _timings(List<ui.FrameTiming> timings) => _frames.addAll(timings);

  Future<void> _paint() async {
    // Desktop engines may stop delivering vsync when another window covers
    // this harness. Render through Flutter's warm-up frame API so a memory
    // run cannot hang waiting for visibility. This is not a display-FPS test.
    WidgetsBinding.instance.scheduleWarmUpFrame();
    await WidgetsBinding.instance.endOfFrame.timeout(
      const Duration(seconds: 10),
    );
  }

  Future<void> _run() async {
    final viewport = MediaQuery.sizeOf(context);
    final root = Directory(widget.output);
    await root.create(recursive: true);
    final scratch = await root.createTemp('gui-');
    final store = ReaderStore(File('${scratch.path}/reader.sqlite'));
    _store = store;
    final baseline = ProcessInfo.currentRss;
    var importPeak = baseline;
    var readingPeak = baseline;
    var reading = false;
    final samples = <Map<String, Object>>[];
    final stopwatch = Stopwatch()..start();
    final timer = Timer.periodic(const Duration(milliseconds: 50), (_) {
      final rss = ProcessInfo.currentRss;
      if (reading) {
        if (rss > readingPeak) readingPeak = rss;
      } else if (rss > importPeak) {
        importPeak = rss;
      }
      samples.add({
        'ms': stopwatch.elapsedMilliseconds,
        'phase': reading ? 'reading' : 'import',
        'rssBytes': rss,
      });
    });
    try {
      final fixture = File(widget.fixture);
      final id = await store.addBook('压力测试小说', fixture.absolute.path);
      final progress = await IngestJob().run(
        fixture.path,
        (blocks) => store.addBlocks(id, blocks),
        (progress) {
          if (mounted) {
            setState(
              () => _status =
                  '正在导入 · ${(progress.fraction * 100).toStringAsFixed(0)}%',
            );
          }
        },
        onChapters: (chapters) => store.addChapters(id, chapters),
        onPresentation: fixture.path.toLowerCase().endsWith('.epub')
            ? (runs) => store.addPresentation(id, runs)
            : null,
      );
      if (fixture.path.toLowerCase().endsWith('.epub')) {
        await store.finishPresentation(id);
      }
      await store.setState(id, 'ready');
      _totalUnits = progress.units;
      _totalBlocks = progress.blocks;
      final importMs = stopwatch.elapsedMilliseconds;
      reading = true;
      final readBaseline = ProcessInfo.currentRss;
      readingPeak = readBaseline;
      final latencies = <double>[];
      final cycleRss = <double>[];
      var maxLoadedUnits = 0;
      WidgetsBinding.instance.addTimingsCallback(_timings);
      for (var cycle = 0; cycle < 30 && mounted; cycle++) {
        for (final position in [
          0,
          progress.blocks ~/ 2,
          (progress.blocks - 4).clamp(0, progress.blocks),
        ]) {
          final latency = Stopwatch()..start();
          final window = await store.window(
            id,
            position,
            count: widget.windowBlocks,
          );
          if (!mounted) break;
          setState(() {
            _window = window;
            _revision++;
            _status =
                '第 ${cycle + 1}/30 轮 · 块 ${position + 1}/${progress.blocks}';
          });
          await _paint();
          for (
            var wait = 0;
            wait < 100 && !_sourceLoaded(window.start);
            wait++
          ) {
            await Future<void>.delayed(const Duration(milliseconds: 20));
            await _paint();
          }
          if (!_sourceLoaded(window.start)) throw StateError('连续阅读组件未完成加载');
          if (_readerError != null) throw StateError(_readerError!);
          latencies.add(latency.elapsedMicroseconds / 1000);
          // The window is painted, then released by the next iteration.
          await Future<void>.delayed(const Duration(milliseconds: 100));
          maxLoadedUnits = maxLoadedUnits > _loadedUnits()
              ? maxLoadedUnits
              : _loadedUnits();
        }
        cycleRss.add(ProcessInfo.currentRss / 1048576);
      }
      await Future<void>.delayed(const Duration(seconds: 1));
      WidgetsBinding.instance.removeTimingsCallback(_timings);
      timer.cancel();
      latencies.sort();
      final raster =
          _frames.map((f) => f.rasterDuration.inMicroseconds / 1000).toList()
            ..sort();
      final build =
          _frames.map((f) => f.buildDuration.inMicroseconds / 1000).toList()
            ..sort();
      double? p95(List<double> values) =>
          values.isEmpty ? null : values[(values.length * .95).floor()];
      final report = <String, Object?>{
        'mode': 'Flutter release continuous chapter; lazy slivers; 90 restored source positions',
        'frameScheduling': 'Flutter warm-up frames; independent of window visibility, not display FPS',
        'fixture': fixture.absolute.path,
        'fileBytes': await fixture.length(),
        'utf16Units': progress.units,
        'blocks': progress.blocks,
        'viewport': {'width': viewport.width, 'height': viewport.height},
        'windowBlocks': widget.windowBlocks,
        'importMs': importMs,
        'baselineRssMiB': baseline / 1048576,
        'importPeakRssMiB': importPeak / 1048576,
        'readingBaselineRssMiB': readBaseline / 1048576,
        'readingPeakRssMiB': readingPeak / 1048576,
        'endRssMiB': ProcessInfo.currentRss / 1048576,
        'osPeakRssMiB': ProcessInfo.maxRss / 1048576,
        'maxLoadedTextUnits': maxLoadedUnits,
        'queryAndFrameP95Ms': p95(latencies),
        'rasterP95Ms': p95(raster),
        'buildP95Ms': p95(build),
        'frameCount': _frames.length,
        'cycleRssMiB': cycleRss,
        'limitations': 'RSS is working set, not private commit or total GPU allocation. No PDF or real AI measurement. 30 window cycles, not 30 app restarts.',
      };
      await File('${scratch.path}/report.json')
          .writeAsString(const JsonEncoder.withIndent('  ').convert(report));
      await File('${scratch.path}/rss.csv').writeAsString(
        'ms,phase,rssBytes\n${samples.map((s) => '${s['ms']},${s['phase']},${s['rssBytes']}').join('\n')}\n',
      );
      if (mounted) {
        setState(() => _status = '验证完成 · 报告：${scratch.path}');
        await _paint();
        final boundary =
            _capture.currentContext!.findRenderObject()!
                as RenderRepaintBoundary;
        final screenshot = await boundary.toImage(pixelRatio: 1);
        final data = await screenshot.toByteData(
          format: ui.ImageByteFormat.png,
        );
        await File('${scratch.path}/reader.png')
            .writeAsBytes(data!.buffer.asUint8List());
        screenshot.dispose();
      }
      stdout.writeln('BANDU_GUI_REPORT=${scratch.path}/report.json');
      // Keep the completed view visible for inspection. The launcher owns exit.
    } catch (error, stack) {
      timer.cancel();
      WidgetsBinding.instance.removeTimingsCallback(_timings);
      await File('${scratch.path}/error.txt').writeAsString('$error\n$stack');
      if (mounted) setState(() => _status = '验证失败：$error');
    } finally {
      await store.close();
    }
  }

  List<ReadingWindow> _loaded() {
    final result = <ReadingWindow>[];
    void visit(Element e) {
      if (e.widget is EpubSurface) {
        result.add((e.widget as EpubSurface).window);
        return;
      }
      e.visitChildElements(visit);
    }

    final context = _capture.currentContext;
    if (context is Element) visit(context);
    return result;
  }

  int _loadedUnits() => _loaded().fold(
    0,
    (sum, w) => sum + w.blocks.fold(0, (n, b) => n + b.text.length),
  );
  bool _sourceLoaded(int offset) => _loaded().any(
    (w) => w.start <= offset && w.start + w.text.length > offset,
  );

  @override
  Widget build(BuildContext context) => RepaintBoundary(
    key: _capture,
    child: Scaffold(
      backgroundColor: const Color(0xfff5f3ec),
      appBar: AppBar(title: const Text('伴读 · 阅读性能验证')),
      body: Column(
        children: [
          Padding(padding: const EdgeInsets.all(16), child: Text(_status)),
          const Divider(height: 1),
          Expanded(
            child: _window == null
                ? const Center(child: CircularProgressIndicator())
                : ContinuousReader(
                    key: ValueKey(_revision),
                    store: _store!,
                    bookId: _window!.bookId,
                    chapter: ChapterEntry('连续阅读压力验证', '', 0, _totalUnits),
                    firstOrdinal: 0,
                    lastOrdinal: _totalBlocks - 1,
                    targetOrdinal: _window!.firstOrdinal,
                    targetOffset: _window!.start,
                    fontSize: 20,
                    onSelection: (_) {},
                    onPosition: (_) {},
                    onError: (e) => _readerError = e,
                  ),
          ),
        ],
      ),
    ),
  );
}
