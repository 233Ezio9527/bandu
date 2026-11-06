// Diagnostic-only entry. Normal packages always build lib/main.dart.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';

import 'data/reader_store.dart';
import 'main.dart' as app;
import 'ui/epub_surface.dart';
import 'ui/explanation_view.dart';
import 'ui/ai_markdown.dart';
import 'ui/source_highlights.dart';
import 'ui/ai_usage_page.dart';
import 'ui/ai_quota_page.dart';
import 'ui/analysis_page.dart';
import 'ui/idea_editor.dart';
import 'ui/summary_editor.dart';
import 'diagnostics/report_probe.dart';
import 'diagnostics/many_images_probe.dart';
import 'diagnostics/as_read_probe.dart';
import 'diagnostics/chapter_editor_probe.dart';
import 'diagnostics/reading_palette_probe.dart';
import 'diagnostics/api_configuration_probe.dart';
import 'diagnostics/usage_cost_probe.dart';
import 'diagnostics/idea_management_probe.dart';
import 'diagnostics/idea_context_probe.dart';
import 'diagnostics/content_cleanup_probe.dart';
import 'diagnostics/selective_restore_probe.dart';
import 'diagnostics/v1_completion_probe.dart';
import 'diagnostics/text_workflow_probe.dart';
import 'diagnostics/text_workflow_transport.dart';
import 'diagnostics/auxiliary_note_probe.dart';
import 'diagnostics/report_access_probe.dart';
import 'diagnostics/fallback_probe.dart';
import 'diagnostics/markdown_probe.dart';
import 'diagnostics/local_font_probe.dart';
import 'diagnostics/original_identity_probe.dart';
import 'diagnostics/encrypted_backup_probe.dart';
import 'diagnostics/summary_follow_up_probe.dart';
import 'diagnostics/source_versions_probe.dart';
import 'diagnostics/paging_probe.dart';
import 'ui/idea_library.dart';
import 'ui/markdown_image.dart';
import 'ui/companion_topic.dart';
import 'ui/reports_page.dart';
import 'ui/epub_note_page.dart';

class _ProbeBinding extends WidgetsFlutterBinding {
  final _clock = Stopwatch()..start();
  @override
  void handleBeginFrame(Duration? rawTimeStamp) =>
      super.handleBeginFrame(_clock.elapsed);
}

Future<void> main(List<String> args) async {
  _ProbeBinding();
  PaintingBinding.instance.imageCache.maximumSizeBytes = 32 * 1024 * 1024;
  final option = args.where((a) => a.startsWith('--library=')).single;
  final root = Directory(option.substring('--library='.length));
  final marker = jsonDecode(
    await File('${root.path}/memory-probe-input.json').readAsString(),
  ) as Map<String, dynamic>;
  if (marker['synthetic'] != true || marker['realRequests'] != 0) {
    throw StateError('An explicit synthetic fixture is required');
  }
  final encryptedOnly = marker['encryptedOnly'] == true;
  final summaryOnly = marker['summaryOnly'] == true;
  final sourceVersionsOnly = marker['sourceVersionsOnly'] == true;
  final pagingOnly = marker['pagingOnly'] == true;
  final ideaContextsOnly = marker['ideaContextsOnly'] == true;
  final contentCleanupOnly = marker['contentCleanupOnly'] == true;
  final selectiveRestoreOnly = marker['selectiveRestoreOnly'] == true;
  final v1CompletionUi = marker['v1CompletionUi'] == true;
  final textWorkflowV2 = marker['textWorkflowRevision'] == 2;
  if (textWorkflowV2 &&
      (!v1CompletionUi ||
          marker['expectedSyntheticRequests'] != 2 ||
          marker['requireOsForeground'] != true ||
          !RegExp(r'-r(?:[2-9]|[1-9][0-9]+)$').hasMatch(root.path))) {
    throw StateError('Explicit fresh r2 full text workflow required');
  }
  if (marker.containsKey('textWorkflowRevision') && !textWorkflowV2) {
    throw StateError('Unsupported text workflow revision');
  }
  if (v1CompletionUi &&
      [
        encryptedOnly,
        summaryOnly,
        sourceVersionsOnly,
        pagingOnly,
        ideaContextsOnly,
        contentCleanupOnly,
        selectiveRestoreOnly,
      ].any((value) => value)) {
    throw StateError('V1 UI cycles require the ordinary complete-app probe');
  }
  if ([
        encryptedOnly,
        summaryOnly,
        sourceVersionsOnly,
        pagingOnly,
        ideaContextsOnly,
        contentCleanupOnly,
        selectiveRestoreOnly,
      ].where((v) => v).length >
      1) {
    throw StateError('Choose one dedicated probe');
  }
  final cycles = marker['cycles'] as int? ?? 4;
  if (encryptedOnly ? cycles != 2 : cycles < 4 || cycles > 30) {
    throw StateError('Invalid diagnostic cycles');
  }
  if (contentCleanupOnly) {
    final resolved = await root.resolveSymbolicLinks();
    if (!RegExp(
      r'^D:[\\/]codex-toolchains[\\/]benchmarks[\\/]bandu-full-v056-cleanup-[^\\/]+$',
      caseSensitive: false,
    ).hasMatch(resolved)) {
      throw StateError('Owned D-drive cleanup benchmark root required');
    }
  }
  if (selectiveRestoreOnly &&
      !RegExp(
        r'^D:[\\/]codex-toolchains[\\/]benchmarks[\\/]bandu-full-v05[78]-restore-[^\\/]+$',
        caseSensitive: false,
      ).hasMatch(await root.resolveSymbolicLinks())) {
    throw StateError('Owned D-drive selective-restore benchmark required');
  }
  final store = ReaderStore(File('${root.path}/reader.sqlite'));
  var attemptedRequests = 0;
  final textTransport = textWorkflowV2 ? TextWorkflowTransport(root) : null;
  final frameworkErrors = <String>[];
  FlutterError.onError = (details) {
    frameworkErrors.add(details.exceptionAsString());
    FlutterError.presentError(details);
  };
  final boundary = GlobalKey();
  runApp(
    RepaintBoundary(
      key: boundary,
      child: app.BanduApp(
        store: store,
        library: Directory('${root.path}/originals'),
        container: root,
        vault: textWorkflowV2 ? TextWorkflowVault() : null,
        requestFactory: () {
          attemptedRequests++;
          if (textTransport != null) return textTransport.create();
          throw StateError('Network disabled in memory probe');
        },
      ),
    ),
  );
  final probe = _Probe(
    root,
    boundary,
    screenshots: !args.contains('--no-screenshots'),
    cycles: cycles,
    compactCycles: marker['compactCycles'] == true,
    expectHighlights: (marker['highlights'] as int? ?? 0) > 0,
    store: store,
    usageRecords: marker['usageRecords'] as int? ?? 0,
    quotaUi: marker['quotaUi'] == true,
    analysisUi: marker['analysisUi'] == true,
    reportUi: marker['reportUi'] == true,
    ideaUi: marker['ideaUi'] == true,
    epubNotes: marker['epubNotes'] == true,
    reportAccess: marker['reportAccess'] == true,
    fallbackUi: marker['fallbackUi'] == true,
    markdownUi: marker['markdownUi'] == true,
    localFontUi: marker['localFontUi'] == true,
    originalIdentity: marker['originalIdentity'] == true,
    v1CompletionUi: v1CompletionUi,
  );
  try {
    if (selectiveRestoreOnly) {
      await runSelectiveRestoreProbe(
        store: store,
        root: root,
        wait: probe.wait,
        frames: probe.frames,
        sample: (name) => probe.sample(name),
      );
    } else if (contentCleanupOnly) {
      await runContentCleanupProbe(
        store: store,
        root: root,
        wait: probe.wait,
        frames: probe.frames,
        sample: (name) => probe.sample(name),
      );
    } else if (ideaContextsOnly) {
      await runIdeaContextProbe(
        store: store,
        root: root,
        wait: probe.wait,
        frames: probe.frames,
        sample: (name) => probe.sample(name),
      );
    } else if (pagingOnly) {
      await runPagingProbe(
        store: store,
        root: root,
        wait: probe.wait,
        frames: probe.frames,
        sample: (name) => probe.sample(name),
      );
    } else if (sourceVersionsOnly) {
      await runSourceVersionsProbe(
        store: store,
        root: root,
        wait: probe.wait,
        frames: probe.frames,
        sample: (name) => probe.sample(name),
        uniqueTail: marker['fullSourceScan'] == true
            ? marker['uniqueTail'] as String
            : '',
      );
      if (marker['manyImages'] == true) {
        await runManyImagesProbe(
          store: store,
          root: root,
          wait: probe.wait,
          frames: probe.frames,
          sample: (name) => probe.sample(name),
        );
      }
    } else if (summaryOnly) {
      await runSummaryFollowUpProbe(
        historyVisibility: marker['historyVisibility'] == true,
        store: store,
        root: root,
        wait: probe.wait,
        frames: probe.frames,
        sample: (name) => probe.sample(name),
      );
    } else if (encryptedOnly) {
      await runEncryptedBackupProbe(
        store: store,
        includeCredentials: marker['credentialBackup'] == true,
        root: root,
        wait: probe.wait,
        elements: probe.elements,
        frames: probe.frames,
        sample: (name) => probe.sample(name),
      );
    } else {
      if (textTransport != null) {
        await probe.wait(
          (w) => w is InkWell && w.key == const ValueKey('shelf-open-1'),
        );
        await waitForTextWorkflowStart(root, probe.frames);
      }
      await probe.run();
      if (textTransport != null) {
        await runTextWorkflow(
          root: root,
          store: store,
          boundary: boundary,
          transport: textTransport,
          wait: probe.wait,
          frames: probe.frames,
          sample: (name) => probe.sample(name),
        );
      }
    }
    if (frameworkErrors.isNotEmpty) {
      throw StateError('Framework errors: $frameworkErrors');
    }
    runApp(const SizedBox.shrink());
    await probe.frames(const Duration(milliseconds: 200));
    await store.close();
    await File('${root.path}/report.json').writeAsString(
      const JsonEncoder.withIndent('  ').convert({
        'verified': true,
        'mode': textWorkflowV2
            ? 'Complete BanduApp Release; original30cycles/90jumps plus foreground-observed real import cancel/reselection, framework cross-paragraph selection, controlled3.5MB stream with actual paging/font/tail and paused background analysis. Callback/pointer instrumentation is not physical OS input or ordinary latency/FPS.'
            : v1CompletionUi
            ? 'Complete BanduApp, Windows Release, 20M-unit source and 1000 prebuilt AI histories, $cycles reader reopen/navigation cycles with panel/toolbar/chrome callbacks; first/last cycle theme, native PDF import-preview cancellation and cover-crop dialog resource lifecycles'
            : selectiveRestoreOnly
            ? 'Complete BanduApp, Windows Release, 20M-unit source and 1000 prebuilt AI results, four dependency-preview/cancel and full selective-copy preparation/discard cycles; final staged snapshot retained without activation'
            : contentCleanupOnly
            ? 'Complete BanduApp, Windows Release, 20M-unit source, 1000 prebuilt AI records including 3.5MB body, four metadata cleanup cycles, old-source cleanup and backup inspection, callback navigation'
            : ideaContextsOnly
            ? 'Complete BanduApp, Windows Release, 20M-unit book, 20 notes with 160 raw/AI attachments, four composer/editor/summary/follow-up cycles, callback navigation'
            : pagingOnly
            ? 'Complete BanduApp, Windows Release, trusted 20M-unit chapter, 160 forward and 96 backward pages, close and reopen, callback navigation'
            : sourceVersionsOnly
            ? 'Complete BanduApp, Windows Release, immutable update of 20M-unit source, bounded exact matching, four old/new reader navigation cycles'
            : summaryOnly
            ? 'Complete BanduApp, Windows Release, one large book, 1000 summary records, four local synthetic follow-up cycles, callback navigation'
            : encryptedOnly
            ? 'Complete BanduApp, Windows Release, one large book, encrypted backup and cancelled restore, two cycles, callback navigation'
            : 'Complete BanduApp, Windows Release, hidden window, forced wall-clock warm-up frames, callback navigation',
        'input': marker,
        'attemptedRequests': attemptedRequests,
        'realNetworkRequests': 0,
        'textWorkflowRevision': textWorkflowV2 ? 2 : null,
        'syntheticDispatches': textTransport?.dispatches ?? 0,
        'imageCacheLimitMiB': 32,
        'screenshotsCaptured': probe.screenshots,
        'rendererArgument':
            args.where((a) => a.startsWith('--renderer=')).firstOrNull ??
            'platform default',
        'historyMarkdownVerified':
            !encryptedOnly &&
            !summaryOnly &&
            !sourceVersionsOnly &&
            !ideaContextsOnly &&
            !contentCleanupOnly &&
            !selectiveRestoreOnly &&
            !pagingOnly,
        'contentCleanupVerified': contentCleanupOnly,
        'selectiveRestoreVerified': selectiveRestoreOnly,
        'v1CompletionUiVerified': v1CompletionUi,
        'v1CompletionCycleReports': v1CompletionUi ? cycles : 0,
        'pagingVerified': pagingOnly,
        'ideaContextsVerified': ideaContextsOnly,
        'sourceVersionsVerified': sourceVersionsOnly,
        'manyImagesVerified':
            sourceVersionsOnly && marker['manyImages'] == true,
        'summaryFollowUpVerified': summaryOnly,
        'historyVisibilityVerified':
            summaryOnly && marker['historyVisibility'] == true,
        'encryptedBackupVerified': encryptedOnly,
        'libraryClosedBeforeReport': true,
        'peakRssMiB': ProcessInfo.maxRss / 1048576,
        'phases': probe.phases,
        'limits': textWorkflowV2
            ? 'Finite native foreground observations; framework input and warm-up instrumentation, not physical OS gestures, ordinary latency/displayedFPS, integratedGPU or physicalAndroid PSS. Startup/gate and instrumentation overhead are included.'
            : 'Not a foreground FPS, real gesture, GPU, Android PSS or long-duration test.',
      }),
    );
  } catch (e, st) {
    await File('${root.path}/error.txt').writeAsString('$e\n$st');
  } finally {
    runApp(const SizedBox.shrink());
    await probe.frames(const Duration(milliseconds: 200));
    await store.close();
  }
}

class _Probe {
  _Probe(
    this.root,
    this.boundary, {
    required this.screenshots,
    required this.cycles,
    required this.compactCycles,
    required this.expectHighlights,
    required this.store,
    required this.usageRecords,
    required this.quotaUi,
    required this.analysisUi,
    required this.reportUi,
    required this.ideaUi,
    required this.epubNotes,
    required this.reportAccess,
    required this.fallbackUi,
    required this.markdownUi,
    required this.localFontUi,
    required this.originalIdentity,
    required this.v1CompletionUi,
  });
  final Directory root;
  final GlobalKey boundary;
  final bool screenshots;
  final int cycles;
  final bool compactCycles, expectHighlights;
  final ReaderStore store;
  final int usageRecords;
  final bool quotaUi;
  final bool analysisUi;
  final bool reportUi;
  final bool ideaUi;
  final bool epubNotes;
  final bool reportAccess;
  final bool fallbackUi;
  final bool markdownUi;
  final bool localFontUi;
  final bool originalIdentity;
  final bool v1CompletionUi;
  final phases = <Map<String, Object>>[];
  final watch = Stopwatch()..start();
  List<Element> elements() {
    final result = <Element>[];
    void visit(Element e) {
      result.add(e);
      e.visitChildren(visit);
    }

    final element = WidgetsBinding.instance.rootElement;
    if (element != null) visit(element);
    return result;
  }

  Future<void> frames(Duration duration) async {
    final until = watch.elapsed + duration;
    do {
      WidgetsBinding.instance.scheduleWarmUpFrame();
      await WidgetsBinding.instance.endOfFrame.timeout(
        const Duration(seconds: 10),
      );
      await Future<void>.delayed(const Duration(milliseconds: 30));
    } while (watch.elapsed < until);
  }

  Future<Element> wait(bool Function(Widget) predicate) async {
    final deadline = watch.elapsed + const Duration(seconds: 45);
    while (watch.elapsed < deadline) {
      for (final e in elements()) {
        if (predicate(e.widget)) return e;
      }
      await frames(const Duration(milliseconds: 120));
    }
    throw StateError('Widget not found; stage=${phases.lastOrNull}');
  }

  Future<void> icon(String tooltip) async {
    final e = await wait(
      (w) => w is IconButton && w.tooltip == tooltip && w.onPressed != null,
    );
    (e.widget as IconButton).onPressed!();
    await frames(const Duration(milliseconds: 500));
  }

  Future<void> sample(String name, {bool screenshot = false}) async {
    await frames(const Duration(seconds: 2));
    final tree = elements();
    phases.add({
      'name': name,
      'ms': watch.elapsedMilliseconds,
      'utcMs': DateTime.now().toUtc().millisecondsSinceEpoch,
      'rssMiB': ProcessInfo.currentRss / 1048576,
      'peakRssMiB': ProcessInfo.maxRss / 1048576,
      'mountedElements': tree.length,
      'reportResultPages': tree
          .where((e) => e.widget is ReportResultsPage)
          .length,
      'readerSurfaces': tree.where((e) => e.widget is EpubSurface).length,
      'ideaEditorPages': tree.where((e) => e.widget is IdeaEditorPage).length,
      'summaryHistoryPages': tree
          .where((e) => e.widget is IdeaHistoryPage)
          .length,
      'summaryEditorPages': tree
          .where((e) => e.widget is SummaryEditorPage)
          .length,
      'epubNotePages': tree.where((e) => e.widget is EpubNotePage).length,
      'localFontProbePages': tree
          .where((e) => e.widget is LocalFontProbePage)
          .length,
      'companionTopicPages': tree
          .where((e) => e.widget is CompanionTopicPage)
          .length,
      'markdownProbePages': tree
          .where((e) => e.widget is MarkdownProbePage)
          .length,
      'markdownImageWidgets': tree
          .where((e) => e.widget is MarkdownImage)
          .length,
      'mountedUsageRows': tree.where((e) {
        final key = e.widget.key;
        return e.widget is Card &&
            key is ValueKey<String> &&
            key.value.startsWith('usage-row-');
      }).length,
      'savedHighlightRanges': tree
          .where((e) => e.widget is EpubSurface)
          .fold<int>(
            0,
            (sum, e) => sum + (e.widget as EpubSurface).savedHighlights.length,
          ),
      'paintedHighlightRectangles': tree
          .where((e) => e.widget is CustomPaint)
          .map((e) => (e.widget as CustomPaint).painter)
          .whereType<SourceHighlightPainter>()
          .fold<int>(0, (sum, painter) => sum + painter.paintedRectangles),
    });
    await File('${root.path}/stage.json')
        .writeAsString(jsonEncode(phases.last));
    if (screenshot && screenshots) {
      final render =
          boundary.currentContext!.findRenderObject()! as RenderRepaintBoundary;
      final image = await render.toImage(pixelRatio: 1);
      final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
      await File('${root.path}/$name.png')
          .writeAsBytes(bytes!.buffer.asUint8List());
      image.dispose();
    }
  }

  Future<void> run() async {
    await wait((w) => w is InkWell && w.key == const ValueKey('shelf-open-1'));
    if (usageRecords != 0 && usageRecords != 10000) {
      throw StateError('Invalid synthetic usage count');
    }
    if (usageRecords > 0) {
      final now = DateTime.now().toUtc().toIso8601String();
      await store.transaction(() async {
        for (var offset = 0; offset < usageRecords; offset += 256) {
          await store.batch((batch) {
            for (
              var i = offset;
              i < (offset + 256).clamp(0, usageRecords);
              i++
            ) {
              batch.customStatement(
                '''INSERT INTO ai_usage_attempts

                (book_id,call_id,attempt,task,profile_id,profile_name,model,input_bytes,message_count,output_bytes,output_limit,reported_total,state,started,updated)

                VALUES(1,?,1,'explanation','memory','本地模拟·不联网','synthetic',900,2,300,2048,?,'complete',?,?)''',
                ['memory-usage-$i', i % 10 == 0 ? null : 400, now, now],
              );
            }
          });
        }
      });
    }
    await sample('shelf-start', screenshot: true);
    for (var cycle = 0; cycle < cycles; cycle++) {
      final book = await wait(
        (w) => w is InkWell && w.key == const ValueKey('shelf-open-1'),
      );
      (book.widget as InkWell).onTap!();
      await wait((w) => w is EpubSurface);
      await sample('reader-open-$cycle', screenshot: cycle == 0);
      if (v1CompletionUi) {
        await runV1CompletionProbeCycle(
          store: store,
          root: root,
          cycle: cycle,
          cycles: cycles,
          wait: wait,
          frames: frames,
          sample: (name) => sample(name),
        );
      }
      if (analysisUi && [0, cycles ~/ 2 - 1, cycles - 1].contains(cycle)) {
        final menu = await wait(
          (w) => w is PopupMenuButton<String> && w.tooltip == '更多',
        );
        (menu.widget as PopupMenuButton<String>).onSelected!('analysis');
        final page = await wait((w) => w is AnalysisPage);
        final estimate = await wait(
          (w) =>
              w is FilledButton &&
              w.child is Text &&
              (w.child as Text).data == '本地统计与用量估算' &&
              w.onPressed != null,
        );
        await sample('analysis-before-$cycle');
        final previous = (page.widget as AnalysisPage).controller.lastEstimate;
        (estimate.widget as FilledButton).onPressed!();
        final controller = (page.widget as AnalysisPage).controller;
        final deadline = watch.elapsed + const Duration(seconds: 60);
        while (identical(controller.lastEstimate, previous) ||
            controller.preparing) {
          await frames(const Duration(milliseconds: 100));
          if (watch.elapsed > deadline) {
            throw StateError('Large analysis estimate timed out');
          }
        }
        final result = controller.lastEstimate!;
        if (result.rawUnits != 20000000 ||
            result.requests == 0 ||
            result.source.book.id != 1) {
          throw StateError('Large analysis estimate differs');
        }
        await File('${root.path}/analysis-estimate-$cycle.json')
            .writeAsString(jsonEncode(result.toJson()));
        await sample('analysis-after-$cycle');
        if (reportUi && cycle == 0) {
          final id = await controller.prepare(result, mode: 'full');
          final progress = await store.analysisProgress(id);
          if (progress.total != result.packets ||
              progress.complete != result.packets - result.requests) {
            throw StateError('Large analysis descriptors differ from estimate');
          }
          await File('${root.path}/analysis-preparation.json').writeAsString(
            jsonEncode({
              'jobId': id,
              'segments': progress.total,
              'completed': progress.complete,
              'units': result.rawUnits,
              'canonicalSha256Utf8': result.canonicalSha256,
              'realRequests': 0,
              'preparedWithoutModel': true,
            }),
          );
          await sample('analysis-prepared-$cycle');
        }
        Navigator.of(page).pop();
        await frames(const Duration(milliseconds: 500));
      }
      if (reportUi && cycle == 0) {
        await runReportMemoryProbe(
          store: store,
          root: root,
          wait: wait,
          frames: frames,
          sample: (name) => sample(name),
        );
        await runAsReadAdmissionProbe(
          store: store,
          root: root,
          wait: wait,
          frames: frames,
          sample: (name) => sample(name),
        );
        await runChapterEditorProbe(
          store: store,
          root: root,
          wait: wait,
          frames: frames,
          sample: (name) => sample(name),
        );
        await runReadingPaletteProbe(
          store: store,
          root: root,
          wait: wait,
          frames: frames,
          sample: (name) => sample(name),
        );
        if (ideaUi) {
          if (reportAccess) {
            await runReportAccessProbe(
              store: store,
              root: root,
              wait: wait,
              frames: frames,
              sample: (name) => sample(name),
            );
          }
          if (epubNotes) {
            await runAuxiliaryNoteProbe(
              store: store,
              root: root,
              wait: wait,
              frames: frames,
              sample: (name) => sample(name),
            );
          }
          if (fallbackUi) {
            await runFallbackProbe(
              store: store,
              root: root,
              wait: wait,
              frames: frames,
              sample: (name) => sample(name),
            );
          }
          if (markdownUi) {
            await runMarkdownProbe(
              store: store,
              root: root,
              wait: wait,
              frames: frames,
              sample: (name) => sample(name),
            );
          }
          if (localFontUi) {
            await runLocalFontProbe(
              store: store,
              root: root,
              wait: wait,
              frames: frames,
              sample: (name) => sample(name),
            );
          }
          if (originalIdentity) {
            await runOriginalIdentityProbe(
              store: store,
              root: root,
              frames: frames,
              sample: (name) => sample(name),
            );
          }
          await runUsageCostProbe(
            store: store,
            root: root,
            wait: wait,
            frames: frames,
            sample: (name) => sample(name),
          );
          await runApiConfigurationProbe(
            root: root,
            wait: wait,
            frames: frames,
            sample: (name) => sample(name),
          );
          await runIdeaManagementProbe(
            store: store,
            root: root,
            wait: wait,
            frames: frames,
            sample: (name) => sample(name),
          );
        }
      }
      for (final percent in compactCycles ? [50, 99, 0] : [25, 75, 99, 0]) {
        final menu = await wait(
          (w) => w is PopupMenuButton<String> && w.tooltip == '更多',
        );
        (menu.widget as PopupMenuButton<String>).onSelected!('progress');
        final input = await wait(
          (w) => w is TextField && w.key == const ValueKey('progress-percent'),
        );
        (input.widget as TextField).controller!.text = '$percent';
        final jump = await wait(
          (w) =>
              w is FilledButton &&
              w.child is Text &&
              (w.child! as Text).data == '跳转',
        );
        (jump.widget as FilledButton).onPressed!();
        await frames(const Duration(milliseconds: 600));
        await wait((w) => w is EpubSurface);
        await sample('reader-$cycle-$percent');
        if (expectHighlights &&
            percent == 0 &&
            phases.last['paintedHighlightRectangles'] == 0) {
          throw StateError(
            'Saved highlights were not loaded into mounted text',
          );
        }
      }
      if (!compactCycles ||
          cycle == 0 ||
          cycle == cycles ~/ 2 - 1 ||
          cycle == cycles - 1) {
        await icon('解释历史');
        await wait((w) => w is ExplanationHistoryPage);
        await wait((w) => w is ExpansionTile);
        await sample('history-$cycle', screenshot: cycle == 0);
        final tile = await wait((w) => w is ExpansionTile);
        ExpansibleController? controller;
        void descend(Element e) {
          controller ??= ExpansibleController.maybeOf(e);
          e.visitChildren(descend);
        }

        tile.visitChildren(descend);
        if (controller == null) {
          throw StateError('History expansion controller absent');
        }
        controller!.expand();
        await frames(const Duration(milliseconds: 800));
        if (!elements().any((e) => e.widget is AiMarkdown)) {
          final reveal = await wait((w) => w is Text && w.data == '主动查看这条旧记录');
          var pressed = false;
          reveal.visitAncestorElements((e) {
            if (e.widget case TextButton(:final onPressed)) {
              onPressed!();
              pressed = true;
              return false;
            }
            return true;
          });
          if (!pressed) {
            throw StateError('Explicit history reveal button absent');
          }
        }
        await wait((w) => w is AiMarkdown);
        await sample('history-expanded-$cycle', screenshot: cycle == 0);
        // Exercise the complete long answer, not only its initially visible
        // viewport. This catches retained paragraph resources after scrolling.
        final markdown = await wait((w) => w is AiMarkdown);
        ScrollController? answerScroll;
        void findAnswerScroll(Element element) {
          if (element.widget case ListView(:final controller)) {
            answerScroll ??= controller;
          }
          element.visitChildren(findAnswerScroll);
        }

        markdown.visitChildren(findAnswerScroll);
        final answer = answerScroll;
        if (answer != null) {
          var atEnd = false;
          for (var step = 0; step < 200; step++) {
            if (!answer.hasClients) {
              throw StateError('Answer viewport detached');
            }
            final position = answer.position;
            if (position.extentAfter < 1) {
              await frames(const Duration(milliseconds: 150));
              if (answer.position.extentAfter < 1) {
                atEnd = true;
                break;
              }
            }
            answer.jumpTo(
              (answer.offset + position.viewportDimension * .8).clamp(
                0,
                position.maxScrollExtent,
              ),
            );
            await frames(const Duration(milliseconds: 100));
          }
          if (!atEnd) throw StateError('Long answer tail was not reached');
          final tail = elements()
              .where((e) => e.widget is RichText)
              .any(
                (e) => (e.widget as RichText).text.toPlainText().contains(
                  '本地样本 79',
                ),
              );
          if (!tail) throw StateError('The final answer heading is absent');
          await sample('history-scrolled-tail-$cycle');
        }
        final page = await wait((w) => w is ExplanationHistoryPage);
        Navigator.of(page).pop();
        await frames(const Duration(milliseconds: 500));
        if (usageRecords > 0) {
          final menu = await wait(
            (w) => w is PopupMenuButton<String> && w.tooltip == '更多',
          );
          (menu.widget as PopupMenuButton<String>).onSelected!('usage');
          final usagePage = await wait((w) => w is AiUsagePage);
          await wait(
            (w) => w is Card && w.key == const ValueKey('usage-summary'),
          );
          final totals = await store.usageTotals(bookId: 1);
          if (totals.calls != usageRecords ||
              totals.reportedTokens != 3600000 ||
              totals.unknownAttempts != 1000) {
            throw StateError('Synthetic usage totals differ');
          }
          await sample('usage-$cycle');
          if (quotaUi) {
            final filters = await wait(
              (w) =>
                  w is TextButton && w.key == const ValueKey('usage-filters'),
            );
            (filters.widget as TextButton).onPressed!();
            await wait(
              (w) =>
                  w is AlertDialog &&
                  w.title is Text &&
                  (w.title as Text).data == '筛选 AI 用量',
            );
            await sample('filters-$cycle');
            final cancel = await wait(
              (w) =>
                  w is TextButton &&
                  w.child is Text &&
                  (w.child as Text).data == '取消',
            );
            (cancel.widget as TextButton).onPressed!();
            await frames(const Duration(milliseconds: 500));
            final quota = await wait(
              (w) => w is TextButton && w.key == const ValueKey('usage-quota'),
            );
            (quota.widget as TextButton).onPressed!();
            final quotaPage = await wait((w) => w is AiQuotaPage);
            await wait((w) => w is Text && w.data == '本轮接口报告 3600000 token');
            await sample('quota-$cycle');
            Navigator.of(quotaPage).pop();
            await frames(const Duration(milliseconds: 500));
          }
          Navigator.of(usagePage).pop();
          await frames(const Duration(milliseconds: 500));
        }
      }
      await icon('返回书架');
      await wait(
        (w) => w is InkWell && w.key == const ValueKey('shelf-open-1'),
      );
      await sample('shelf-return-$cycle');
    }
    await frames(const Duration(seconds: 10));
    await sample('shelf-idle', screenshot: true);
  }
}
