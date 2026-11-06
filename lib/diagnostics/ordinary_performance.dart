// Optional measurement observer compiled into the ordinary application.
// With no explicit owned-fixture argument, no observer, files or handlers exist.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' show FrameTiming, FramePhase, PlatformDispatcher;

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';

import '../ai/chat_client.dart';
import '../ai/key_vault.dart';
import '../core/read_scope.dart';
import 'ordinary_thread_cpu.dart';

/// Identifies original-text scrolls without relying on runtime type strings.
abstract interface class OrdinaryReaderViewport {}

class OrdinaryPerformance {
  OrdinaryPerformance._(this.root, this.runId, this.mode, this._sink);
  static OrdinaryPerformance? current;
  final Directory root;
  final String runId;
  final String mode;
  bool get passive => mode != 'latency';
  final IOSink _sink;
  final _clock = Stopwatch()..start();
  static const _native = MethodChannel('dev.bandu/ordinary-performance');
  Future<void> _writes = Future<void>.value();
  Future<void> _nativeWork = Future<void>.value();
  final _rasterFence = OrdinaryFrameRasterFence();
  int _sequence = 0, _frames = 0, _latestAction = 0;
  int _latestActionMicros = 0;
  int _latestNativeMessage = 0, _latestVirtualKey = 0;
  bool _closed = false, _shelfReady = false;
  String _lastViewport = '';
  int? _bookId;
  int _scrollSequence = 0;
  final _scrollSessions = <int, int>{};
  Timer? _nativePoll;
  bool _polling = false;
  int _discardedEvents = 0;
  OrdinaryThreadCpu? _cpu;

  /// Call after binding initialization, BEFORE reading the user support path.
  static Future<OrdinaryPerformance?> open(List<String> args) async {
    final roots = args.where((arg) => arg.startsWith('--ordinary-perf-root='));
    final runs = args.where((arg) => arg.startsWith('--ordinary-perf-run='));
    final modes = args.where((arg) => arg.startsWith('--ordinary-perf-mode='));
    final switches = args.where((arg) => arg.startsWith('--ordinary-perf-'));
    if (switches.isEmpty) return null;
    if (!Platform.isWindows ||
        switches.length != 2 + modes.length ||
        modes.length > 1 ||
        roots.length != 1 ||
        runs.length != 1 ||
        current != null) {
      throw StateError(
        'One explicit Windows ordinary-performance fixture/run required',
      );
    }
    final supplied = Directory(
      roots.single.substring('--ordinary-perf-root='.length),
    );
    final runId = runs.single.substring('--ordinary-perf-run='.length);
    final mode = modes.isEmpty
        ? 'latency'
        : modes.single.substring('--ordinary-perf-mode='.length);
    final ownedShape = RegExp(
      r'^D:[\\/]codex-toolchains[\\/]benchmarks[\\/]bandu-perf-v058-[^\\/]+$',
      caseSensitive: false,
    );
    if (!const ['latency', 'cadence', 'boundary'].contains(mode) ||
        !ownedShape.hasMatch(supplied.path) ||
        !RegExp(r'^[a-z0-9][a-z0-9_-]{0,63}$').hasMatch(runId)) {
      throw StateError(
        'Known D-drive ordinary performance root and simple run ID required',
      );
    }
    final resolved = await supplied.resolveSymbolicLinks();
    if (!ownedShape.hasMatch(resolved)) {
      throw StateError(
        'The performance root resolves outside its owned directory',
      );
    }
    final root = Directory(resolved);
    Future<File> ownedFile(String name) async {
      final file = File('${root.path}${Platform.pathSeparator}$name');
      if ((await FileSystemEntity.type(file.path, followLinks: false)) !=
              FileSystemEntityType.file ||
          !(await file.resolveSymbolicLinks()).startsWith(
            '${root.path}${Platform.pathSeparator}',
          )) {
        throw StateError('Ordinary-performance input is linked or missing');
      }
      return file;
    }

    final marker = jsonDecode(
      await (await ownedFile('ordinary-perf-input.json')).readAsString(),
    ) as Map;
    if (marker['synthetic'] != true ||
        marker['ordinaryPerf'] != true ||
        marker['realRequests'] != 0 ||
        marker['books'] != 1000 ||
        marker['sourceUnits'] != 3000000 ||
        marker['mainBookId'] != 1) {
      throw StateError(
        'Prepared 3M-unit/1000-book ordinary-performance fixture required',
      );
    }
    await ownedFile('reader.sqlite');
    final source = await ownedFile('originals/perf-source.txt');
    if (await source.length() != marker['sourceBytes']) {
      throw StateError('Prepared ordinary-performance original differs');
    }
    final output = File('${root.path}/ordinary-perf-$runId.jsonl');
    if (await FileSystemEntity.type(output.path, followLinks: false) !=
        FileSystemEntityType.notFound) {
      throw StateError('Ordinary-performance run ID already exists');
    }
    final session = OrdinaryPerformance._(
      root,
      runId,
      mode,
      output.openWrite(),
    );
    current = session;
    final nativeClock = await _native
        .invokeMapMethod<String, Object?>('enable', {
          'passive': session.passive,
        })
        .timeout(const Duration(seconds: 10));
    if (nativeClock == null || nativeClock['qpcFrequency'] is! int) {
      throw StateError(
        'The ordinary Windows runner has no native clock observer',
      );
    }
    HardwareKeyboard.instance.addHandler(session._key);
    SchedulerBinding.instance.addTimingsCallback(session._timings);
    if (session.passive) {
      session._cpu = OrdinaryThreadCpu.open();
      session._nativePoll = Timer.periodic(const Duration(milliseconds: 250), (
        _,
      ) {
        unawaited(session._pollNative());
      });
    }
    session._emit('dart-observer-open', {
      'pid': pid,
      'runId': runId,
      'mode': mode,
      'root': root.path,
      'observerOverheadIncluded': true,
      'noForcedGc': true,
      'noWarmUpFramesScheduled': true,
      'frameTimingMeaning':
          'Framework build/raster timestamps; not OS presentation.',
      'presentationFenceMeaning': 'Wait for exact framework frameNumber raster report before native DWM observation. Release timing reports may be batched for 1000ms; this observer delay is included in the conservative upper bound.',
    });
    session._emit('native-clock-enabled', nativeClock);
    if (session.passive) {
      // Snapshot overhead is retained, never subtracted from actual samples.
      for (var i = 0; i < 32; i++) {
        session.measureBoundary(
          'empty-counter-calibration',
          const {},
          () => null,
        );
      }
    }
    return session;
  }

  final KeyVault vault = _NoKeys();
  ChatRequest Function() get requestFactory => () {
    _emit('blocked-network-attempt');
    throw StateError(
      'No AI requests are permitted in ordinary performance measurement',
    );
  };

  Widget wrap(Widget child) =>
      _OrdinaryPerformanceObserver(session: this, child: child);

  void _emit(String kind, [Map<String, Object?> fields = const {}]) {
    if (_closed) return;
    if (_sequence >= (passive ? 65535 : 8192)) {
      _discardedEvents++;
      return;
    }
    final line = jsonEncode({
      'event': kind,
      'sequence': ++_sequence,
      'utcMicros': DateTime.now().toUtc().microsecondsSinceEpoch,
      'sessionMicros': _clock.elapsedMicroseconds,
      ...fields,
    });
    // Serialize flushing and writes. IOSink forbids writing while a flush is
    // outstanding; logging must not throw into a native input callback.
    _writes = _writes.then((_) async {
      _sink.writeln(line);
      if (kind != 'frame-timing' &&
          kind != 'natural-frame' &&
          kind != 'reader-scroll-update' &&
          kind != 'native-cadence') {
        await _sink.flush();
      }
    });
  }

  void _measureDwm(
    String label,
    Map<String, Object?> evidence, {
    required int evidenceUtcMicros,
  }) {
    if (passive) {
      return; // No observer-induced frames or raster waits in cadence.
    }
    final requestSequence = _sequence;
    final targetFrameNumber = PlatformDispatcher.instance.frameData.frameNumber;
    final evidenceSessionMicros = _clock.elapsedMicroseconds;
    final expectedMessage = label == 'shelf-ready' ? 0 : _latestNativeMessage;
    final expectedKey = label == 'shelf-ready' ? 0 : _latestVirtualKey;
    _nativeWork = _nativeWork
        .then((_) async {
          if (_closed) return;
          // A next-frame callback alone is insufficient: the pinned rasterizer
          // yields between queued pipeline items. An older item could trigger
          // that callback. First prove that THIS post-frame scene rasterized.
          final rasterTiming = await _rasterFence.waitFor(targetFrameNumber);
          final rasterFenceArrivalUtcMicros = DateTime.now()
              .toUtc()
              .microsecondsSinceEpoch;
          final rasterFenceWaitMicros =
              _clock.elapsedMicroseconds - evidenceSessionMicros;
          _emit('target-frame-raster-fence', {
            'requestedByEventSequence': requestSequence,
            'targetFrameNumber': targetFrameNumber,
            'rasterFenceMatched': rasterTiming.frameNumber == targetFrameNumber,
            'rasterFinishMicros': rasterTiming.timestampInMicroseconds(
              FramePhase.rasterFinish,
            ),
            'rasterFinishWallTimeMicros': rasterTiming.timestampInMicroseconds(
              FramePhase.rasterFinishWallTime,
            ),
            'rasterFenceArrivalUtcMicros': rasterFenceArrivalUtcMicros,
            'rasterFenceWaitMicros': rasterFenceWaitMicros,
            'meaning': 'Exact target frame raster completion; not OS presentation. Timing report batching/queue delay is included in subsequent upper bound.',
          });
          final token = await _native
              .invokeMethod<int>('arm', {
                'label': label,
                'evidenceUtcMicros': evidenceUtcMicros,
                'expectedInputMessage': expectedMessage,
                'expectedVirtualKey': expectedKey,
                'rasterFenceFrameNumber': rasterTiming.frameNumber,
                'rasterFenceArrivalUtcMicros': rasterFenceArrivalUtcMicros,
              })
              .timeout(const Duration(seconds: 15));
          if (token == null) {
            throw StateError('Native DWM measurement was not armed');
          }
          // The exact target scene has already rasterized. An extra ordinary
          // vsync drives native observation on static pages; never warm up.
          SchedulerBinding.instance.scheduleFrame();
          final result = await _native
              .invokeMapMethod<String, Object?>('wait', token)
              .timeout(const Duration(seconds: 15));
          if (result == null) {
            throw StateError('Native DWM observation is missing');
          }
          _emit('native-dwm-complete', {
            'requestedByEventSequence': requestSequence,
            'evidence': evidence,
            'evidenceUtcMicros': evidenceUtcMicros,
            ...result,
            'targetFrameNumber': targetFrameNumber,
            'rasterFenceMatched': rasterTiming.frameNumber == targetFrameNumber,
            'rasterFenceWaitMicros': rasterFenceWaitMicros,
            'targetRasterFinishWallTimeMicros': rasterTiming
                .timestampInMicroseconds(FramePhase.rasterFinishWallTime),
            'notPhotonLatency': true,
            'upperBoundIncludesAdditionalRegularFrameAndDwmWait': true,
            'upperBoundIncludesReleaseTimingReportBatchDelay': true,
          });
        })
        .catchError((Object error) {
          _emit('native-dwm-error', {
            'label': label,
            'requestedByEventSequence': requestSequence,
            'targetFrameNumber': targetFrameNumber,
            'error': '$error',
          });
        });
  }

  void _input(
    String kind, {
    required int engineMicros,
    String? key,
    Offset? position,
    bool action = false,
    int virtualKey = 0,
  }) {
    _emit(kind, {
      'engineTimestampMicros': engineMicros,
      'key': ?key,
      if (position != null) 'position': [position.dx, position.dy],
    });
    if (action) {
      _latestAction = _sequence;
      _latestActionMicros = _clock.elapsedMicroseconds;
      _latestNativeMessage = kind == 'native-key-down' ? 0x100 : 0x201;
      _latestVirtualKey = virtualKey;
    }
  }

  bool _key(KeyEvent event) {
    if (!const [
      LogicalKeyboardKey.pageDown,
      LogicalKeyboardKey.pageUp,
      LogicalKeyboardKey.arrowLeft,
      LogicalKeyboardKey.arrowRight,
      LogicalKeyboardKey.home,
      LogicalKeyboardKey.end,
    ].contains(event.logicalKey)) {
      return false;
    }
    _input(
      event is KeyUpEvent ? 'native-key-up' : 'native-key-down',
      engineMicros: event.timeStamp.inMicroseconds,
      key: event.logicalKey.keyLabel,
      action: event is! KeyUpEvent,
      virtualKey: event.logicalKey == LogicalKeyboardKey.pageDown
          ? 0x22
          : event.logicalKey == LogicalKeyboardKey.pageUp
          ? 0x21
          : event.logicalKey == LogicalKeyboardKey.arrowLeft
          ? 0x25
          : event.logicalKey == LogicalKeyboardKey.arrowRight
          ? 0x27
          : event.logicalKey == LogicalKeyboardKey.home
          ? 0x24
          : 0x23,
    );
    return false; // Observe actual native input without handling or synthesizing it.
  }

  void bookOpening(int bookId) {
    // Reopening the same saved viewport still needs a new readiness sample.
    _lastViewport = '';
    _bookId = bookId;
    _emit('framework-book-open-request', {'bookId': bookId});
  }

  void noteReaderViewport(int bookId, List<SourceRange> ranges) {
    if (ranges.isEmpty) return;
    final bounded = ranges
        .take(16)
        .map((range) => [range.start, range.end])
        .toList();
    final signature = '$bookId:${jsonEncode(bounded)}';
    if (_lastViewport == signature) return;
    _lastViewport = signature;
    final evidenceUtcMicros = DateTime.now().toUtc().microsecondsSinceEpoch;
    _emit('framework-reader-visible', {
      'bookId': bookId,
      'evidenceUtcMicros': evidenceUtcMicros,
      'targetFrameNumber': PlatformDispatcher.instance.frameData.frameNumber,
      'ranges': bounded,
      'latestNativeActionSequence': _latestAction,
      'uiCallbackAfterNativeActionMicros': _latestAction == 0
          ? null
          : _clock.elapsedMicroseconds - _latestActionMicros,
      'meaning':
          'Canonical glyph visibility callback, not an OS-present timestamp.',
    });
    _measureDwm('reader-visible', {
      'bookId': bookId,
      'ranges': bounded,
    }, evidenceUtcMicros: evidenceUtcMicros);
  }

  void _timings(List<FrameTiming> timings) {
    for (final timing in timings) {
      _rasterFence.add(timing);
      if (!passive &&
          _frames++ >= 20 &&
          (_latestAction == 0 ||
              _clock.elapsedMicroseconds - _latestActionMicros > 2000000)) {
        continue;
      }
      _emit('frame-timing', {
        'frameNumber': timing.frameNumber,
        'vsyncStartMicros': timing.timestampInMicroseconds(
          FramePhase.vsyncStart,
        ),
        'buildStartMicros': timing.timestampInMicroseconds(
          FramePhase.buildStart,
        ),
        'buildFinishMicros': timing.timestampInMicroseconds(
          FramePhase.buildFinish,
        ),
        'rasterFinishMicros': timing.timestampInMicroseconds(
          FramePhase.rasterFinish,
        ),
        'buildMicros': timing.buildDuration.inMicroseconds,
        'rasterMicros': timing.rasterDuration.inMicroseconds,
        'totalSpanMicros': timing.totalSpan.inMicroseconds,
        'latestNativeActionSequenceAtCallback': _latestAction,
        'arrivalCorrelationOnly': !passive,
      });
    }
  }

  void _observeShelf(Element root) {
    if (_shelfReady || _closed) return;
    var ready = false;
    void visit(Element element) {
      if (ready) return;
      final widget = element.widget;
      if (widget is InkWell &&
          widget.key == const ValueKey('shelf-open-1') &&
          widget.onTap != null) {
        ready = true;
      } else {
        element.visitChildren(visit);
      }
    }

    visit(root);
    if (ready) {
      _shelfReady = true;
      final evidenceUtcMicros = DateTime.now().toUtc().microsecondsSinceEpoch;
      _emit('framework-shelf-controls-ready', {
        'evidenceUtcMicros': evidenceUtcMicros,
        'targetFrameNumber': PlatformDispatcher.instance.frameData.frameNumber,
        'firstSyntheticBookControlBuiltAndEnabled': true,
        'meaning': 'Post-frame enabled shelf control; external real input/capture must verify operability and visible pixels.',
      });
      _measureDwm('shelf-ready', {
        'firstSyntheticBookControlBuiltAndEnabled': true,
      }, evidenceUtcMicros: evidenceUtcMicros);
    }
  }

  Future<void> close() async {
    if (_closed) return;
    _nativePoll?.cancel();
    if (passive) await _pollNative();
    await _nativeWork;
    _emit('observer-closed', {'discardedEvents': _discardedEvents});
    _closed = true;
    HardwareKeyboard.instance.removeHandler(_key);
    SchedulerBinding.instance.removeTimingsCallback(_timings);
    if (identical(current, this)) current = null;
    await _writes;
    await _sink.flush();
    await _sink.close();
    _cpu?.close();
  }

  Future<void> _pollNative() async {
    if (_polling || _closed) return;
    _polling = true;
    try {
      final data = await _native.invokeMapMethod<String, Object?>(
        'drain-cadence',
      );
      if (data == null) throw StateError('Native cadence timeline missing');
      _emit('native-cadence', data);
    } catch (error) {
      _emit('native-cadence-error', {'error': '$error'});
    } finally {
      _polling = false;
    }
  }

  /// Logs the unmodified synchronous region, not its containing awaited turn.
  /// Thread counters have coarse effective resolution; zero deltas are retained.
  T measureBoundary<T>(
    String kind,
    Map<String, Object?> metadata,
    T Function() work,
  ) {
    if (!passive) return work();
    final start = _clock.elapsedMicroseconds;
    final before = _cpu?.snapshot();
    Object? failure;
    Object? result;
    try {
      final value = work();
      result = value;
      return value;
    } catch (error) {
      failure = error;
      rethrow;
    } finally {
      final after = _cpu?.snapshot();
      final elapsed = _clock.elapsedMicroseconds - start;
      _emit('boundary-cpu', {
        'kind': kind,
        ...metadata,
        'canonicalViewportSignature': _lastViewport,
        'frameNumber': PlatformDispatcher.instance.frameData.frameNumber,
        'wallMicrosIncludingCounterSnapshots': elapsed,
        'before': before,
        'after': after,
        'outcome': failure != null
            ? 'threw'
            : result == null
            ? 'null'
            : result == false
            ? 'false'
            : 'value',
        'sameThread':
            before?['threadId'] == after?['threadId'] && before != null,
        'counterOverheadNotSubtracted': true,
        'cyclesMustNotBeConvertedToTime': true,
        'threadTimeUnit100nsDoesNotProveEffectiveResolution': true,
      });
    }
  }

  void _naturalFrame() {
    if (_closed || !passive) return;
    _emit('natural-frame', {
      'frameNumber': PlatformDispatcher.instance.frameData.frameNumber,
      'systemVsyncStartMicros':
          SchedulerBinding.instance.currentSystemFrameTimeStamp.inMicroseconds,
      'bookId': _bookId,
      'activeReaderScrolls': _scrollSessions.values.toList(),
      'canonicalViewportSignature': _lastViewport,
      'noFrameRequestedByObserver': true,
    });
  }

  bool _scroll(ScrollNotification notification) {
    if (!passive || notification.context == null) return false;
    var reader = false;
    var count = 0;
    notification.context!.visitAncestorElements((element) {
      if (element.widget is OrdinaryReaderViewport) {
        reader = true;
      }
      return !reader && ++count < 64;
    });
    if (!reader) return false;
    final key = identityHashCode(notification.context);
    final isStart = notification is ScrollStartNotification;
    final isEnd = notification is ScrollEndNotification;
    if (isStart) _scrollSessions[key] = ++_scrollSequence;
    _emit(
      isStart
          ? 'reader-scroll-start'
          : isEnd
          ? 'reader-scroll-end'
          : 'reader-scroll-update',
      {
        'scrollId': _scrollSessions[key],
        'bookId': _bookId,
        'pixels': notification.metrics.pixels,
        'viewportDimension': notification.metrics.viewportDimension,
        'axis': notification.metrics.axis.name,
        'depth': notification.depth,
        'frameNumber': PlatformDispatcher.instance.frameData.frameNumber,
        'dragDetailsPresent': notification is ScrollUpdateNotification
            ? notification.dragDetails != null
            : notification is ScrollStartNotification
            ? notification.dragDetails != null
            : false,
        'continuousReaderAncestor': true,
        'canonicalViewportSignature': _lastViewport,
      },
    );
    if (isEnd) _scrollSessions.remove(key);
    return false;
  }
}

/// Matches a framework scene to its own completed raster report. A different
/// frame (even a newer one) cannot prove that the target scene was submitted.
class OrdinaryFrameRasterFence {
  final _recent = <int, FrameTiming>{};
  final _pending = <int, Completer<FrameTiming>>{};

  void add(FrameTiming timing) {
    if (timing.frameNumber < 0) return;
    _recent[timing.frameNumber] = timing;
    while (_recent.length > 128) {
      _recent.remove(_recent.keys.first);
    }
    _pending.remove(timing.frameNumber)?.complete(timing);
  }

  Future<FrameTiming> waitFor(int frameNumber) {
    if (frameNumber < 0) {
      return Future.error(
        StateError('A real framework frame number is required'),
      );
    }
    final ready = _recent[frameNumber];
    if (ready != null) return Future.value(ready);
    final pending = _pending.putIfAbsent(
      frameNumber,
      Completer<FrameTiming>.new,
    );
    return pending.future.timeout(
      const Duration(seconds: 15),
      onTimeout: () {
        if (identical(_pending[frameNumber], pending)) {
          _pending.remove(frameNumber);
        }
        throw StateError('The exact target frame raster report is missing');
      },
    );
  }
}

class _NoKeys implements KeyVault {
  @override
  Future<String?> read(String id) async => null;
  @override
  Future<void> write(String id, String value) async =>
      throw StateError('Performance fixture has no credential storage');
  @override
  Future<void> delete(String id) async =>
      throw StateError('Performance fixture has no credential storage');
}

class _OrdinaryPerformanceObserver extends StatefulWidget {
  const _OrdinaryPerformanceObserver({
    required this.session,
    required this.child,
  });
  final OrdinaryPerformance session;
  final Widget child;
  @override
  State<_OrdinaryPerformanceObserver> createState() =>
      _OrdinaryPerformanceObserverState();
}

class _OrdinaryPerformanceObserverState
    extends State<_OrdinaryPerformanceObserver> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPersistentFrameCallback((_) {
      if (!mounted) return;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          widget.session._naturalFrame();
          widget.session._observeShelf(context as Element);
        }
      });
    });
  }

  @override
  Widget build(BuildContext context) => Listener(
    behavior: HitTestBehavior.translucent,
    onPointerDown: (event) => widget.session._input(
      'native-pointer-down',
      engineMicros: event.timeStamp.inMicroseconds,
      position: event.position,
    ),
    onPointerUp: (event) => widget.session._input(
      'native-pointer-up',
      engineMicros: event.timeStamp.inMicroseconds,
      position: event.position,
      action: true,
    ),
    onPointerMove: widget.session.passive
        ? (event) => widget.session._input(
            'native-pointer-move',
            engineMicros: event.timeStamp.inMicroseconds,
            position: event.position,
          )
        : null,
    onPointerSignal: widget.session.passive
        ? (event) => widget.session._input(
            'native-pointer-signal',
            engineMicros: event.timeStamp.inMicroseconds,
            position: event.position,
          )
        : null,
    onPointerCancel: widget.session.passive
        ? (event) => widget.session._input(
            'native-pointer-cancel',
            engineMicros: event.timeStamp.inMicroseconds,
            position: event.position,
          )
        : null,
    child: NotificationListener<ScrollNotification>(
      onNotification: widget.session._scroll,
      child: widget.child,
    ),
  );
  @override
  void dispose() {
    unawaited(widget.session.close());
    super.dispose();
  }
}
