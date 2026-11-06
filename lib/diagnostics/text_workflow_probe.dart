// Complete-app memory workflow. Production callbacks/framework pointer input;
// never claimed to be physical OS input or ordinary latency/FPS measurement.
import 'dart:async';
import 'dart:convert';
import 'dart:ffi' as ffi;
import 'dart:io';
import 'dart:ui' as ui;

import 'package:crypto/crypto.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';

import '../ai/models.dart';
import '../ai/repository.dart';
import '../core/ingest_worker.dart';
import '../core/read_scope.dart';
import '../data/book_import.dart';
import '../data/reader_store.dart';
import '../data/shelf_repository.dart';
import '../ui/ai_markdown.dart';
import '../ui/analysis_page.dart';
import '../ui/continuous_reader.dart';
import '../ui/epub_surface.dart';
import '../ui/reader_workspace.dart';
import '../ui/shelf_view.dart';
import 'text_workflow_transport.dart';

class _Foreground {
  _Foreground() {
    if (!Platform.isWindows) throw StateError('Windows OS sampler required');
    final kernel = ffi.DynamicLibrary.open('kernel32.dll');
    final user = ffi.DynamicLibrary.open('user32.dll');
    final allocate = kernel
        .lookupFunction<
          ffi.Pointer<ffi.Void> Function(
            ffi.Pointer<ffi.Void>,
            ffi.IntPtr,
            ffi.Uint32,
            ffi.Uint32,
          ),
          ffi.Pointer<ffi.Void> Function(ffi.Pointer<ffi.Void>, int, int, int)
        >('VirtualAlloc');
    memory = allocate(ffi.nullptr, 4096, 0x3000, 4).cast<ffi.Uint32>();
    if (memory.address == 0) {
      throw StateError('Foreground observer allocation failed');
    }
    foreground = user
        .lookupFunction<
          ffi.Pointer<ffi.Void> Function(),
          ffi.Pointer<ffi.Void> Function()
        >('GetForegroundWindow');
    owner = user
        .lookupFunction<
          ffi.Uint32 Function(ffi.Pointer<ffi.Void>, ffi.Pointer<ffi.Uint32>),
          int Function(ffi.Pointer<ffi.Void>, ffi.Pointer<ffi.Uint32>)
        >('GetWindowThreadProcessId');
    free = kernel
        .lookupFunction<
          ffi.Int32 Function(ffi.Pointer<ffi.Void>, ffi.IntPtr, ffi.Uint32),
          int Function(ffi.Pointer<ffi.Void>, int, int)
        >('VirtualFree');
  }
  late final ffi.Pointer<ffi.Uint32> memory;
  late final ffi.Pointer<ffi.Void> Function() foreground;
  late final int Function(ffi.Pointer<ffi.Void>, ffi.Pointer<ffi.Uint32>) owner;
  late final int Function(ffi.Pointer<ffi.Void>, int, int) free;
  Map<String, Object> read() {
    memory.value = 0;
    final window = foreground();
    final thread = owner(window, memory);
    return {
      'processId': pid,
      'foregroundProcessId': memory.value,
      'foregroundThreadId': thread,
      'foregroundWindow': window.address,
      'ownWindowForegroundObserved': thread != 0 && memory.value == pid,
    };
  }

  void close() => free(memory.cast(), 0, 0x8000);
}

List<Element> _tree([Element? base]) {
  final result = <Element>[];
  void visit(Element e) {
    result.add(e);
    e.visitChildren(visit);
  }

  final start = base ?? WidgetsBinding.instance.rootElement;
  if (start != null) visit(start);
  return result;
}

Future<void> waitForTextWorkflowStart(
  Directory root,
  Future<void> Function(Duration) frames,
) async {
  final nonce = '$pid-${DateTime.now().toUtc().microsecondsSinceEpoch}';
  final ready = File('${root.path}/text-workflow-ready.json');
  final gate = File('${root.path}/text-workflow-start.json');
  if (await ready.exists() || await gate.exists()) {
    throw StateError('Fresh workflow ready/start gate required');
  }
  await ready.writeAsString(
    jsonEncode({
      'format': 'text-workflow-v058-ready',
      'processId': pid,
      'nonce': nonce,
      'utcMs': DateTime.now().toUtc().millisecondsSinceEpoch,
    }),
    flush: true,
  );
  final clock = Stopwatch()..start();
  while (!await gate.exists()) {
    if (clock.elapsed > const Duration(seconds: 90)) {
      throw StateError('Awaiting explicit Sky foreground start gate timed out');
    }
    await frames(const Duration(milliseconds: 100));
  }
  final raw = jsonDecode(await gate.readAsString()) as Map;
  if (raw['format'] != 'text-workflow-v058-start' ||
      raw['processId'] != pid ||
      raw['nonce'] != nonce ||
      raw['operator'] != 'Sky') {
    throw StateError('Wrong workflow process/nonce/operator start gate');
  }
  final marker = jsonDecode(
    await File('${root.path}/memory-probe-input.json').readAsString(),
  ) as Map;
  final inputFile = File('${root.path}/text-workflow-input.json');
  if ((await sha256.bind(inputFile.openRead()).first).toString() !=
      marker['textWorkflowInputSha256']) {
    throw StateError('Workflow immutable oracle changed');
  }
  final input = jsonDecode(await inputFile.readAsString()) as Map;
  final answer = File('${root.path}/text-workflow-input/answer.md');
  final expectedAnswer = input['answer'] as Map;
  if (await answer.resolveSymbolicLinks() !=
          '${await root.resolveSymbolicLinks()}${Platform.pathSeparator}text-workflow-input${Platform.pathSeparator}answer.md' ||
      await answer.length() != 3500000 ||
      expectedAnswer['bytes'] != 3500000 ||
      (await sha256.bind(answer.openRead()).first).toString() !=
          expectedAnswer['sha256']) {
    throw StateError('Workflow controlled answer changed/escaped owned input');
  }
  final foreground = _Foreground();
  try {
    final observed = foreground.read();
    await File('${root.path}/text-workflow-start-observation.json')
        .writeAsString(
          jsonEncode({
            ...observed,
            'nonce': nonce,
            'utcMs': DateTime.now().toUtc().millisecondsSinceEpoch,
          }),
          flush: true,
        );
    if (observed['ownWindowForegroundObserved'] != true) {
      throw StateError('Start gate did not observe owned foreground window');
    }
  } finally {
    foreground.close();
  }
}

Future<void> runTextWorkflow({
  required Directory root,
  required ReaderStore store,
  required GlobalKey boundary,
  required TextWorkflowTransport transport,
  required Future<Element> Function(bool Function(Widget)) wait,
  required Future<void> Function(Duration) frames,
  required Future<void> Function(String) sample,
}) async {
  final marker = jsonDecode(
    await File('${root.path}/memory-probe-input.json').readAsString(),
  ) as Map;
  final resolved = await root.resolveSymbolicLinks();
  if (!RegExp(
        r'^D:[\\/]codex-toolchains[\\/]benchmarks[\\/]bandu-full-v058-[^\\/]+-r(?:[2-9]|[1-9][0-9]+)$',
        caseSensitive: false,
      ).hasMatch(resolved) ||
      marker['textWorkflowRevision'] != 2 ||
      marker['synthetic'] != true ||
      marker['realRequests'] != 0 ||
      marker['expectedSyntheticRequests'] != 2 ||
      marker['requireOsForeground'] != true) {
    throw StateError('Fresh owned explicit r2 workflow marker required');
  }
  final foreground = _Foreground();
  final events = <Map<String, Object?>>[];
  final report = <String, Object?>{
    'format': 'text-workflow-v058-r2',
    'synthetic': true,
    'processId': pid,
    'realNetworkRequests': 0,
    'inputMethod': 'Production callbacks and dispatched Flutter mouse events, not OS gestures.',
    'forcedGc': false,
    'cacheTrimmed': false,
    'events': events,
  };
  Future<void> stage(
    String name, [
    Map<String, Object?> extra = const {},
  ]) async {
    final observationUtcMs = DateTime.now().toUtc().millisecondsSinceEpoch;
    await sample('workflow-$name');
    final observed = foreground.read();
    final event = <String, Object?>{
      'sequence': events.length,
      'name': name,
      'utcMs': DateTime.now().toUtc().millisecondsSinceEpoch,
      'observationUtcMs': observationUtcMs,
      ...observed,
      ...extra,
    };
    events.add(event);
    await File('${root.path}/text-workflow-events.jsonl').writeAsString(
      '${jsonEncode(event)}\n',
      mode: FileMode.append,
      flush: true,
    );
    if (observed['ownWindowForegroundObserved'] != true) {
      throw StateError('Workflow $name did not observe the app OS foreground');
    }
  }

  Future<T> pumping<T>(Future<T> future) async {
    T? value;
    Object? error;
    StackTrace? trace;
    var done = false;
    unawaited(
      future.then(
        (result) {
          value = result;
          done = true;
        },
        onError: (Object e, StackTrace st) {
          error = e;
          trace = st;
          done = true;
        },
      ),
    );
    final timer = Stopwatch()..start();
    while (!done) {
      await frames(const Duration(milliseconds: 100));
      if (timer.elapsed > const Duration(minutes: 4)) {
        throw StateError('Workflow operation timed out');
      }
    }
    if (error != null) Error.throwWithStackTrace(error!, trace!);
    return value as T;
  }

  Future<void> press(bool Function(Widget) predicate) async {
    final element = await wait(predicate);
    final widget = element.widget;
    if (widget is IconButton && widget.onPressed != null) {
      widget.onPressed!();
    } else if (widget is ButtonStyleButton && widget.onPressed != null) {
      widget.onPressed!();
    } else {
      throw StateError('Workflow action disabled');
    }
    await frames(const Duration(milliseconds: 300));
  }

  Future<void> icon(String tooltip) => press(
    (w) => w is IconButton && w.tooltip == tooltip && w.onPressed != null,
  );
  Future<void> textAction(String text) async {
    final element = await wait((w) => w is Text && w.data == text);
    ButtonStyleButton? button;
    element.visitAncestorElements((parent) {
      if (parent.widget is ButtonStyleButton) {
        button = parent.widget as ButtonStyleButton;
        return false;
      }
      return true;
    });
    if (button?.onPressed == null) throw StateError('Workflow $text disabled');
    button!.onPressed!();
    await frames(const Duration(milliseconds: 300));
  }

  Future<void> capture(String name) async {
    final render =
        boundary.currentContext!.findRenderObject()! as RenderRepaintBoundary;
    final image = await render.toImage(pixelRatio: 1);
    try {
      final data = (await image.toByteData(format: ui.ImageByteFormat.png))!;
      final bytes = data.buffer.asUint8List();
      await File('${root.path}/workflow-$name.png')
          .writeAsBytes(bytes, flush: true);
      report['screenshot-$name'] = {
        'file': 'workflow-$name.png',
        'sha256': sha256.convert(bytes).toString(),
        'bytes': bytes.length,
      };
    } finally {
      image.dispose();
    }
  }

  Future<Element> reader() => wait((w) => w is ContinuousReader);
  Map<String, Object?> viewport(Element element) {
    final clips = _tree(element).where(
      (e) => e.widget is ClipRect && (e.widget as ClipRect).clipper != null,
    );
    final clip = clips.isEmpty ? element : clips.first;
    final box = clip.findRenderObject()! as RenderBox;
    final local = clip.widget is ClipRect
        ? (clip.widget as ClipRect).clipper!.getClip(box.size)
        : Offset.zero & box.size;
    final rect = local.shift(box.localToGlobal(Offset.zero));
    final ranges = <SourceRange>[];
    for (final surface in _tree(
      element,
    ).where((e) => e.widget is EpubSurface)) {
      ranges.addAll(
        ((surface as StatefulElement).state as EpubSurfaceState).visibleRanges(
          rect,
        ),
      );
    }
    ranges.sort((a, b) => a.start.compareTo(b.start));
    if (ranges.isEmpty) {
      throw StateError('Workflow has no actual visible source');
    }
    final widget = element.widget as ContinuousReader;
    return {
      'bookId': widget.bookId,
      'fontSize': widget.fontSize,
      'mode': widget.experience.readingMode,
      'ranges': ranges.map((r) => [r.start, r.end]).toList(),
      'viewport': [rect.left, rect.top, rect.right, rect.bottom],
    };
  }

  try {
    await stage('begin');
    final source = File('${root.path}/originals/probe.txt');
    final library = Directory('${root.path}/originals');
    final copyJob = BookImportJob(store, library);
    var copied = 0;
    Stream<List<int>> cancelledCopy() async* {
      await for (final bytes in source.openRead()) {
        copied += bytes.length;
        yield bytes;
        if (copied >= 1048576) {
          copyJob.cancel();
          return;
        }
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    }

    final copyResult = await pumping(
      copyJob.run('workflow-copy-cancel.txt', cancelledCopy()),
    );
    if (copyResult.status != BookImportStatus.paused ||
        copyResult.bookId != null ||
        copied < 1048576) {
      throw StateError('Workflow copy cancellation failed');
    }
    await stage('copy-cancelled', {
      'status': copyResult.status.name,
      'bookId': copyResult.bookId,
      'sourceBytesRead': copied,
    });
    final indexJob = BookImportJob(store, library);
    final indexProgress = <Map<String, Object?>>[];
    final indexResult = await pumping(
      indexJob.run(
        'workflow-index-cancel.txt',
        source.openRead(),
        chooseDuplicate: (_) async => false,
        onProgress: (ImportProgress p) {
          indexProgress.add({
            'utcMs': DateTime.now().toUtc().millisecondsSinceEpoch,
            'bytes': p.bytes,
            'totalBytes': p.totalBytes,
            'blocks': p.blocks,
            'units': p.units,
          });
          if (p.blocks >= 64 && p.units < 20000000) indexJob.cancel();
        },
      ),
    );
    if (indexResult.status != BookImportStatus.paused ||
        indexResult.bookId == null ||
        indexProgress.isEmpty) {
      throw StateError('Workflow index cancellation failed');
    }
    report['indexProgress'] = indexProgress;
    report['cancelledBookId'] = indexResult.bookId;
    await stage('index-cancelled', {
      'bookId': indexResult.bookId,
      'status': indexResult.status.name,
      'lastProgress': indexProgress.last,
    });
    final recoverProgress = <Map<String, Object?>>[];
    final recovered = await pumping(
      BookImportJob(store, library).run(
        'workflow-recovered.txt',
        source.openRead(),
        chooseDuplicate: (_) async => false,
        onProgress: (p) => recoverProgress.add({
          'utcMs': DateTime.now().toUtc().millisecondsSinceEpoch,
          'bytes': p.bytes,
          'totalBytes': p.totalBytes,
          'blocks': p.blocks,
          'units': p.units,
        }),
      ),
    );
    if (recovered.status != BookImportStatus.imported ||
        recovered.bookId == null) {
      throw StateError('Workflow recovery failed');
    }
    final bookId = recovered.bookId!;
    report['recoveredBookId'] = bookId;
    report['recoverProgress'] = recoverProgress;
    await stage('import-recovered', {
      'bookId': bookId,
      'status': recovered.status.name,
    });
    final ai = AiRepository(store);
    await ai.saveProfile(
      const ApiProfile(
        id: 'text-workflow-v2',
        name: 'Synthetic offline memory workflow',
        baseUrl: 'https://example.invalid',
        model: 'synthetic-memory-v2',
        retries: 0,
        maxTokens: 8192,
      ),
    );
    await ai.saveSettings(
      bookId,
      const CompanionSettings(profileId: 'text-workflow-v2', recall: false),
    );
    final shelf = (await wait((w) => w is ShelfView)).widget as ShelfView;
    final record = (await ShelfRepository(store, root).byId(bookId))!.book;
    await pumping(shelf.onOpen(record));
    await frames(const Duration(milliseconds: 500));
    final base = await reader();
    final box = base.findRenderObject()! as RenderBox;
    final rect = box.localToGlobal(Offset.zero) & box.size;
    final paragraphs =
        _tree(base)
            .where(
              (e) =>
                  e.widget is RichText &&
                  e.findRenderObject() is RenderParagraph,
            )
            .map((e) => e.findRenderObject()! as RenderParagraph)
            .where((p) {
              final r = p.localToGlobal(Offset.zero) & p.size;
              return p.text.toPlainText().length > 12 &&
                  rect.contains(r.topLeft) &&
                  rect.contains(r.bottomRight);
            })
            .toList()
          ..sort(
            (a, b) => a
                .localToGlobal(Offset.zero)
                .dy
                .compareTo(b.localToGlobal(Offset.zero).dy),
          );
    if (paragraphs.length < 2) {
      throw StateError('Two visible source paragraphs required');
    }
    Offset caret(RenderParagraph p, int at) => p.localToGlobal(
      p.getOffsetForCaret(TextPosition(offset: at), Rect.zero) +
          const Offset(1, 7),
    );
    final from = caret(paragraphs[0], 2), to = caret(paragraphs[1], 12);
    GestureBinding.instance.handlePointerEvent(
      PointerAddedEvent(
        pointer: 881,
        position: from,
        kind: PointerDeviceKind.mouse,
      ),
    );
    GestureBinding.instance.handlePointerEvent(
      PointerDownEvent(
        pointer: 881,
        position: from,
        kind: PointerDeviceKind.mouse,
        buttons: kPrimaryMouseButton,
      ),
    );
    var previous = from;
    for (var i = 1; i <= 12; i++) {
      final point = Offset.lerp(from, to, i / 12)!;
      GestureBinding.instance.handlePointerEvent(
        PointerMoveEvent(
          pointer: 881,
          position: point,
          delta: point - previous,
          kind: PointerDeviceKind.mouse,
          buttons: kPrimaryMouseButton,
        ),
      );
      previous = point;
      await frames(const Duration(milliseconds: 40));
    }
    GestureBinding.instance.handlePointerEvent(
      PointerUpEvent(pointer: 881, position: to, kind: PointerDeviceKind.mouse),
    );
    await wait(
      (w) => w is Text && RegExp(r'^原文 \[\d+, \d+\)$').hasMatch(w.data ?? ''),
    );
    await textAction('保存划线');
    await stage('cross-paragraph-selection', {
      'from': [from.dx, from.dy],
      'to': [to.dx, to.dy],
      'pointerEvents': 15,
      ...viewport(await reader()),
    });
    transport.allowedTask = 'explanation';
    await textAction('解释选文');
    await wait(
      (_) =>
          transport.active?.started == true &&
          (transport.active?.chunks ?? 0) >= 1,
    );
    final response = transport.active!;
    await stage('stream-reading-start', {
      'chunks': response.chunks,
      ...viewport(await reader()),
    });
    await capture('stream-selection');
    for (final e in _tree(await reader())) {
      if (e is StatefulElement && e.state is SelectionAreaState) {
        (e.state as SelectionAreaState).selectableRegion.clearSelection();
      }
    }
    final workspace =
        (await wait((w) => w is ReaderWorkspace)).widget as ReaderWorkspace;
    workspace.onChange(workspace.value.copyWith(readingMode: 'paged'));
    workspace.onSave();
    await wait(
      (w) => w is ContinuousReader && w.experience.readingMode == 'paged',
    );
    final pages = <Map<String, Object?>>[];
    for (var n = 0; n < 4; n++) {
      await press(
        (w) =>
            w is IconButton &&
            w.key == const ValueKey('reader-page-next') &&
            w.onPressed != null,
      );
      await wait(
        (w) =>
            w is IconButton &&
            w.key == const ValueKey('reader-page-next') &&
            w.onPressed != null,
      );
      final visible = viewport(await reader());
      pages.add({'step': n, 'chunks': response.chunks, ...visible});
      await stage('stream-page-$n', {
        'chunks': response.chunks,
        'complete': response.finished,
        ...visible,
      });
      if (n == 0) response.release.complete();
    }
    final beforeFont = (await reader()).widget as ContinuousReader;
    await icon('增大字号');
    await wait(
      (w) => w is ContinuousReader && w.fontSize == beforeFont.fontSize + 2,
    );
    await stage('stream-font-change', {
      'chunks': response.chunks,
      'complete': response.finished,
      ...viewport(await reader()),
    });
    if (response.finished || response.chunks < 2) {
      throw StateError('No stream progression during reading');
    }
    await capture('stream-paged-font');
    report['pageObservations'] = pages;
    response.tailRelease.complete();
    await wait((_) => response.finished);
    await wait(
      (w) =>
          w is AiMarkdown &&
          w.data.endsWith('TEXT-WORKFLOW-V058-LONG-ANSWER-END\n'),
    );
    await stage('long-answer-complete', {
      'chunks': response.chunks,
      'outputBytes': response.outputBytes,
    });
    final markdown = await wait(
      (w) =>
          w is AiMarkdown &&
          w.data.endsWith('TEXT-WORKFLOW-V058-LONG-ANSWER-END\n'),
    );
    final lists = _tree(markdown)
        .map((e) => e.widget)
        .whereType<ListView>()
        .where((w) => w.controller?.hasClients == true);
    if (lists.length != 1) {
      throw StateError('Long answer production viewport absent');
    }
    final scroll = lists.single.controller!;
    final scrolling = <Map<String, Object>>[];
    for (var n = 0; n < 12; n++) {
      final target = n < 8
          ? scroll.position.maxScrollExtent * (n + 1) / 8
          : scroll.position.maxScrollExtent;
      scroll.jumpTo(target);
      await frames(const Duration(milliseconds: 150));
      scrolling.add({
        'step': n,
        'pixels': scroll.offset,
        'extentAfter': scroll.position.extentAfter,
        'maxScrollExtent': scroll.position.maxScrollExtent,
      });
    }
    final tailElements = _tree(markdown)
        .where((e) => e.widget is RichText)
        .where(
          (e) => (e.widget as RichText).text.toPlainText().contains(
            'TEXT-WORKFLOW-V058-LONG-ANSWER-END',
          ),
        )
        .toList();
    final tail = tailElements.isNotEmpty;
    if (!tail || scroll.position.extentAfter > 1) {
      throw StateError('Long answer actual tail was not reached');
    }
    report['longAnswerScroll'] = scrolling;
    final tailBox = tailElements.last.findRenderObject()! as RenderBox;
    final answerBox = markdown.findRenderObject()! as RenderBox;
    final tailRect = tailBox.localToGlobal(Offset.zero) & tailBox.size;
    final answerRect = answerBox.localToGlobal(Offset.zero) & answerBox.size;
    if (!tailRect.overlaps(answerRect)) {
      throw StateError(
        'Mounted long-answer tail is outside the actual viewport',
      );
    }
    report['longAnswerTail'] = {
      'text': (tailElements.last.widget as RichText).text.toPlainText(),
      'tailRect': [
        tailRect.left,
        tailRect.top,
        tailRect.right,
        tailRect.bottom,
      ],
      'viewportRect': [
        answerRect.left,
        answerRect.top,
        answerRect.right,
        answerRect.bottom,
      ],
      'dataUnits': (markdown.widget as AiMarkdown).data.length,
      'dataSha256': sha256
          .convert(utf8.encode((markdown.widget as AiMarkdown).data))
          .toString(),
    };
    await stage('long-answer-tail', {
      'tailTextMounted': tail,
      'extentAfter': scroll.position.extentAfter,
    });
    await capture('long-answer-tail');
    int mountedLongAnswerUnits() => _tree()
        .map((element) => element.widget)
        .whereType<AiMarkdown>()
        .where(
          (widget) =>
              widget.data.endsWith('TEXT-WORKFLOW-V058-LONG-ANSWER-END\n'),
        )
        .fold(0, (sum, widget) => sum + widget.data.length);
    transport.allowedTask = 'analysis';
    final menu = await wait(
      (w) => w is PopupMenuButton<String> && w.tooltip == '更多',
    );
    (menu.widget as PopupMenuButton<String>).onSelected!('analysis');
    final page = await wait((w) => w is AnalysisPage);
    final controller = (page.widget as AnalysisPage).controller;
    final estimate = await pumping(controller.estimate(bookId));
    final job = await pumping(controller.prepare(estimate, mode: 'full'));
    final running = controller.start(job);
    await wait(
      (_) =>
          transport.active?.task == 'analysis' &&
          transport.active?.started == true &&
          (transport.active?.chunks ?? 0) >= 1,
    );
    final analysisResponse = transport.active!;
    controller.pause();
    Navigator.of(page).pop();
    await frames(const Duration(milliseconds: 400));
    await stage('analysis-reading-start', {
      'jobId': job,
      'chunks': analysisResponse.chunks,
      'mountedLongAnswerUnits': mountedLongAnswerUnits(),
      ...viewport(await reader()),
    });
    await press(
      (w) =>
          w is IconButton &&
          w.key == const ValueKey('reader-page-next') &&
          w.onPressed != null,
    );
    await wait(
      (w) =>
          w is IconButton &&
          w.key == const ValueKey('reader-page-next') &&
          w.onPressed != null,
    );
    await stage('analysis-reading-page', {
      'jobId': job,
      'chunks': analysisResponse.chunks,
      'mountedLongAnswerUnits': mountedLongAnswerUnits(),
      'complete': analysisResponse.finished,
      ...viewport(await reader()),
    });
    await capture('analysis-reading');
    analysisResponse.release.complete();
    await pumping(running);
    await pumping(controller.waitForIdle());
    report['analysisJobId'] = job;
    await stage('analysis-paused', {
      'jobId': job,
      'factories': transport.factories,
      'dispatches': transport.dispatches,
    });
    transport.allowedTask = null;
    await icon('返回书架');
    await wait((w) => w is ShelfView);
    await store.customStatement('VACUUM INTO ?', [
      '${root.path}/text-workflow-post.sqlite',
    ]);
    report['syntheticFactories'] = transport.factories;
    report['syntheticDispatches'] = transport.dispatches;
    report['expectedSyntheticRequests'] = 2;
    await stage('closed');
    await File('${root.path}/text-workflow-probe.json').writeAsString(
      const JsonEncoder.withIndent('  ').convert(report),
      flush: true,
    );
  } finally {
    transport.allowedTask = null;
    foreground.close();
  }
}
