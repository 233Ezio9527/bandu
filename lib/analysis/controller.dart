import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';

import '../ai/chat_client.dart';
import '../ai/fallback_request.dart';
import '../ai/key_vault.dart';
import '../ai/models.dart';
import '../ai/repository.dart';
import '../ai/task_routes.dart';
import '../ai/usage_tracked_request.dart';
import '../ai/work_coordinator.dart';
import '../core/read_scope.dart';
import '../core/as_read_gate.dart';
import '../data/reader_store.dart';
import 'estimate.dart';
import 'parsed_material.dart';
import 'source_packets.dart';
import 'as_read_planner.dart';

Map<String, dynamic> analysisProof(AnalysisPacket packet) => {
  'bookId': packet.source.bookId,
  'start': packet.source.start,
  'end': packet.source.end,
  'text': packet.source.text,
  'hidden': [
    for (final r in packet.source.hidden) [r.start, r.end],
  ],
};

/// Only explicit start/resume grants permission for this process. Persisted
/// jobs never resume themselves after reopening or returning from background.
class AnalysisController extends ChangeNotifier {
  AnalysisController(
    this.repository,
    this.vault, {
    required this.coordinator,
    ChatRequest Function()? requestFactory,
    Duration asReadDelay = const Duration(seconds: 10),
  }) : sources = AnalysisSources(repository.store),
       _requestFactory = requestFactory ?? ChatRequest.new {
    _readGate = AsReadGate(_readReady, delay: asReadDelay);
    _cleanupSubscription = store.generatedRemovals.listen((removed) {
      if (_disposed || !removed.any((key) => key.$1 == 'analysis_output')) {
        return;
      }
      _permission = false;
      _readEpoch++;
      _scan?.cancel();
      _request?.cancel();
      partial = '';
      notice = '解析成果已手动清理；其余记录保留，请手动继续或新建解析';
      _updateReadGate();
      changed();
    });
  }
  final AiRepository repository;
  final KeyVault vault;
  final AnalysisSources sources;
  final AiWorkCoordinator coordinator;
  final ChatRequest Function() _requestFactory;
  ReaderStore get store => repository.store;
  int? activeJobId, activeBookId;
  int? startingJobId;
  bool busy = false,
      preparing = false,
      _permission = false,
      _disposed = false,
      _pumping = false;
  bool _starting = false,
      _asRead = false,
      _retryRead = false,
      _planning = false,
      _readDirty = false;
  int _readEpoch = 0;
  AnalysisReadingView? _readingView;
  late final AsReadGate _readGate;
  late final StreamSubscription<Set<(String, int)>> _cleanupSubscription;
  AsReadPlanner get _readPlanner => AsReadPlanner(store);
  String notice = '', partial = '';
  AnalysisScan? _scan;
  UsageTrackedRequest? _request;
  Future<void>? _work;
  AnalysisSource? _runSource;
  AnalysisEstimate? lastEstimate;
  void changed() {
    if (!_disposed) notifyListeners();
  }

  Future<AnalysisEstimate> estimate(
    int bookId, {
    void Function(int, int)? onProgress,
  }) async {
    if (busy || preparing) throw StateError('请先暂停当前解析任务');
    preparing = true;
    notice = '正在本地统计，不请求 AI';
    changed();
    final scan = _scan = AnalysisScan();
    try {
      final settings = await repository.settings(bookId),
          options = await store.analysisOptions(bookId);
      ApiProfile? profile;
      if ((await repository.profiles()).isNotEmpty) {
        profile = await repository.profileForTask(settings, AiTask.analysis);
      }
      final value = await AnalysisEstimator(sources).estimate(
        bookId,
        scan,
        profile: profile,
        focus: [
          settings.promptForTask(AiTask.analysis),
          options.focus,
        ].where((s) => s.isNotEmpty).join('\n'),
        onProgress: onProgress,
      );
      lastEstimate = value;
      return value;
    } finally {
      preparing = false;
      _scan = null;
      changed();
    }
  }

  Future<int> prepare(
    AnalysisEstimate estimate, {
    required String mode,
    int tokenLimit = 0,
  }) async {
    if (busy || preparing) throw StateError('请先暂停当前解析任务');
    preparing = true;
    notice = '正在准备断点，尚未请求 AI';
    changed();
    final scan = _scan = AnalysisScan();
    int? job;
    try {
      await sources.validate(estimate.source, scan);
      final id = estimate.source.book.id,
          settings = await repository.settings(id),
          options = await store.analysisOptions(id);
      final focus = [
        settings.promptForTask(AiTask.analysis),
        options.focus,
      ].where((s) => s.isNotEmpty).join('\n');
      if (sha256.convert(utf8.encode(focus)).toString() != estimate.focusHash) {
        throw StateError('关注方向已变化，请重新估算');
      }
      job = await store.createAnalysisJob(
        bookId: id,
        mode: mode,
        units: estimate.rawUnits,
        revision: estimate.source.revision,
        tokenLimit: tokenLimit,
        totalSegments: estimate.packets,
        focus: focus,
        source: {
          'dependency': estimate.source.dependency,
          'filterVersion': estimate.source.filterVersion,
          'canonicalSha256Utf8': estimate.canonicalSha256,
        },
        estimate: estimate.toJson(),
      );
      var ordinal = 0;
      final batch = <AnalysisSegmentDraft>[];
      await for (final packet in sources.packets(estimate.source, scan)) {
        batch.add(
          AnalysisSegmentDraft(
            ordinal++,
            packet.source.start,
            packet.source.end,
            sha256.convert(utf8.encode(packet.source.text)).toString(),
            chapterOrdinal: packet.chapterOrdinal,
            empty: packet.source.displayText.trim().isEmpty,
          ),
        );
        if (batch.length == 64) {
          await store.appendAnalysisSegments(job, batch);
          batch.clear();
          scan.check();
        }
      }
      if (batch.isNotEmpty) await store.appendAnalysisSegments(job, batch);
      await sources.validate(estimate.source, scan);
      await store.finishAnalysisPreparation(job);
      await store.saveAnalysisOptions(id, mode, options.focus);
      notice = '准备完成，点击开始后才会请求 AI';
      return job;
    } catch (error) {
      if (job != null && (await store.analysisJob(job))?.status != 'stale') {
        await store.updateAnalysisJob(job, 'paused', error: '准备未完成，请重新估算并创建任务');
      }
      rethrow;
    } finally {
      preparing = false;
      _scan = null;
      changed();
    }
  }

  Future<void> start(int jobId, {bool retryFailed = false}) async {
    if (busy || preparing) throw StateError('已有解析任务，请先暂停');
    busy = true;
    _permission = true;
    _starting = true;
    startingJobId = jobId;
    changed();
    final work = _start(jobId, retryFailed: retryFailed);
    _work = work;
    try {
      await work;
    } catch (_) {
      busy = false;
      _permission = false;
      changed();
      rethrow;
    } finally {
      _starting = false;
      startingJobId = null;
    }
  }

  Future<void> _start(int jobId, {required bool retryFailed}) async {
    final job = await store.analysisJob(jobId);
    if (job == null || !job.prepared || job.status == 'stale') {
      throw StateError('任务未准备完成或已过期，请重新估算');
    }
    final snapshot = await sources.snapshot(job.bookId, AnalysisScan());
    if (snapshot.dependency != job.source['dependency']) {
      throw StateError('原文或过滤已变化，请手动重新解析');
    }
    _runSource = snapshot;
    if ((await store.analysisOptions(job.bookId)).mode == 'none') {
      throw StateError('本书解析已关闭');
    }
    // Validate API/key before granting an in-process run permission.
    final profile = await repository.profileForTask(
      await repository.settings(job.bookId),
      AiTask.analysis,
    );
    if ((await vault.read(profile.credentialStorageId))?.trim().isNotEmpty !=
        true) {
      throw StateError('请先为解析 API 保存密钥');
    }
    if (retryFailed && job.mode != 'asRead') {
      await store.retryAnalysisSegments(jobId);
    }
    if (job.mode == 'asRead') {
      await store.customStatement(
        "UPDATE analysis_segments SET status='pending' WHERE job_id=? AND status='eligible'",
        [jobId],
      );
    }
    if (!_permission || _disposed) throw StateError('解析启动已取消，请手动继续');
    activeJobId = jobId;
    activeBookId = job.bookId;
    _asRead = job.mode == 'asRead';
    _retryRead = _asRead && retryFailed;
    busy = true;
    partial = '';
    notice = '解析已开始';
    changed();
    if (_asRead) {
      final progress = await store.analysisProgress(job.id);
      if (progress.complete == progress.total) {
        await store.updateAnalysisJob(job.id, 'complete');
        busy = false;
        _permission = false;
        notice = '解析完成';
        _updateReadGate();
        changed();
        return;
      }
      _readDirty = true;
      await store.updateAnalysisJob(job.id, 'waiting');
      notice = '等待已读内容满足一章或约 3000 字，并停止翻页或滚动 10 秒';
      _updateReadGate();
      changed();
      return;
    }
    await _pump();
  }

  Future<void> readChanged(int bookId, List<SourceRange> ranges) async {
    if (!_permission ||
        !_asRead ||
        activeBookId != bookId ||
        activeJobId == null) {
      return;
    }
    _readEpoch++;
    _readDirty = true;
    _updateReadGate();
  }

  void readingChanged(AnalysisReadingView view) {
    if (_disposed) return;
    final old = _readingView;
    if (old == null ||
        old.bookId != view.bookId ||
        old.position != view.position ||
        old.active != view.active ||
        old.idle != view.idle ||
        !listEquals(old.visible, view.visible)) {
      _readEpoch++;
      _readDirty = true;
    }
    _readingView = view;
    _updateReadGate();
  }

  void _updateReadGate() => _readGate.update(
    active:
        !_disposed &&
        _permission &&
        _asRead &&
        busy &&
        !_planning &&
        !_pumping &&
        !preparing &&
        _readingView?.active == true &&
        _readingView?.bookId == activeBookId,
    idle: _readingView?.idle == true,
    candidate: _readDirty,
  );

  void _readReady() {
    if (_planning || _pumping || !_permission || _disposed) return;
    _work = _admitRead();
    unawaited(
      _work!.then<void>(
        (_) {},
        onError: (Object error, StackTrace stack) {
          // Timer-driven work has no immediate UI awaiter. Keep shutdown/storage
          // failures handled even if the caller has already left the reader.
          _permission = false;
          busy = false;
          notice = '后台解析已暂停，请检查书库后手动继续';
          _updateReadGate();
          changed();
        },
      ),
    );
  }

  Future<void> _admitRead() async {
    _planning = true;
    _updateReadGate();
    final epoch = _readEpoch;
    try {
      final job = (await store.analysisJob(activeJobId!))!;
      final options = await store.analysisOptions(job.bookId);
      if (job.status == 'stale' ||
          options.revision != job.revision ||
          options.mode != 'asRead') {
        throw StateError('解析依据或方式已变化，请手动重新准备');
      }
      final view = _readingView!;
      final settings = await repository.settings(job.bookId);
      if (_retryRead && (await store.analysisProgress(job.id)).failed == 0) {
        _retryRead = false;
      }
      final ids = await _readPlanner.plan(
        job,
        view,
        settings,
        retryFailed: _retryRead,
        cancelled: () =>
            _disposed ||
            !_permission ||
            _readingView?.active != true ||
            _readingView?.bookId != job.bookId,
      );
      if (!_permission || _disposed) return;
      _readDirty = epoch != _readEpoch;
      if (ids.isEmpty) {
        notice = '等待读完一章或累计约 3000 字尚未解析的已读原文';
        changed();
        return;
      }
      await store.transaction(() async {
        final current = await store.analysisJob(job.id);
        final options = await store.analysisOptions(job.bookId);
        if (current?.status == 'stale' ||
            options.revision != job.revision ||
            options.mode != 'asRead') {
          throw StateError('解析依据或方式已变化，请手动重新准备');
        }
        for (final id in ids) {
          if (!_permission || _disposed) throw StateError('解析已暂停');
          await store.updateAnalysisSegment(id, 'eligible');
        }
      });
      await _pump();
    } catch (error) {
      _permission = false;
      busy = false;
      notice = '$error';
      final id = activeJobId;
      if (id != null && (await store.analysisJob(id))?.status != 'stale') {
        await store.updateAnalysisJob(
          id,
          'paused',
          error: notice.substring(0, math.min(notice.length, 2000)),
        );
      }
      changed();
    } finally {
      _planning = false;
      if (!_permission) {
        busy = false;
        await _pauseWaiting();
      }
      _updateReadGate();
    }
  }

  void pause({bool immediately = false}) {
    _permission = false;
    _updateReadGate();
    _scan?.cancel();
    if (immediately) _request?.cancel();
    notice = immediately ? '已请求暂停，部分输出将保留' : '当前请求结束后暂停';
    changed();
    if (!_pumping && !_starting && !_planning && activeJobId != null) {
      _work = _pauseWaiting().then((_) {
        busy = false;
        changed();
      });
    }
  }

  Future<void> waitForIdle() async {
    await _work;
  }

  Future<void> _pauseWaiting() async {
    final job = await store.analysisJob(activeJobId!);
    if (job != null && ['running', 'waiting'].contains(job.status)) {
      await store.updateAnalysisJob(job.id, 'paused');
    }
  }

  Future<bool> _fullyRead(AnalysisPacket packet) async {
    final source = packet.source;
    if ((await store.imageRanges(
      source.bookId,
      source.start,
      source.end,
    )).isNotEmpty) {
      return false;
    }
    return coversRange([
      ...await store.readRanges(source.bookId, source.start, source.end),
      ...source.hidden,
      for (final match in RegExp(r'\s+').allMatches(source.text))
        SourceRange(source.start + match.start, source.start + match.end),
    ], SourceRange(source.start, source.end));
  }

  Future<void> _guard(
    StoredAnalysisJob job,
    AnalysisPacket packet,
    UsageTrackedRequest request,
    ApiProfile expectedProfile,
  ) async {
    await store.requireAiOriginalAllowed(job.bookId);
    final current = await store.analysisJob(job.id),
        options = await store.analysisOptions(job.bookId);
    final book = await sources.book(job.bookId);
    if (current == null ||
        current.status == 'stale' ||
        options.revision != job.revision ||
        options.mode != job.mode ||
        book.units != job.units ||
        book.state != 'ready' ||
        (await store.filterPolicy(job.bookId)).version !=
            job.source['filterVersion']) {
      throw StateError('解析依据或偏好已变化，请手动重新准备');
    }
    final settings = await repository.settings(job.bookId);
    if ([
              settings.promptForTask(AiTask.analysis),
              options.focus,
            ].where((s) => s.isNotEmpty).join('\n') !=
            job.focus ||
        jsonEncode(
              (await repository.profileForTask(
                settings,
                AiTask.analysis,
              )).requestIdentity(),
            ) !=
            jsonEncode(expectedProfile.requestIdentity())) {
      throw StateError('解析提示词或模型已变化，请重新估算后手动开始');
    }
    if (job.mode == 'asRead' && !await _fullyRead(packet)) {
      throw StateError('这段原文尚未完整读过，未发送');
    }
    if (job.mode == 'asRead' &&
        (_readingView == null ||
            !await _readPlanner.permits(
              job,
              packet.source,
              _readingView!,
              settings,
            ))) {
      throw StateError('本段已不在当前阅读允许范围，请手动继续');
    }
    if (_disposed || request.cancelled || !_permission) {
      throw StateError('解析已暂停，未发送新请求');
    }
  }

  Future<void> _pump() async {
    if (_pumping || activeJobId == null) return;
    _pumping = true;
    try {
      var job = (await store.analysisJob(activeJobId!))!;
      await store.updateAnalysisJob(job.id, 'running');
      while (_permission && !_disposed) {
        final segment = await store.nextAnalysisSegment(
          job.id,
          full: job.mode == 'full',
        );
        if (segment == null) {
          final progress = await store.analysisProgress(job.id);
          final done = progress.complete == progress.total;
          await store.updateAnalysisJob(job.id, done ? 'complete' : 'waiting');
          notice = done
              ? '解析完成'
              : progress.failed > 0
              ? '存在失败分段，可手动重试'
              : '等待继续阅读，跳过的原文不会标记已读';
          if (done) {
            _permission = false;
            busy = false;
          }
          changed();
          break;
        }
        final snapshot = _runSource!;
        if ((await store.analysisOptions(job.bookId)).revision !=
                job.revision ||
            (await store.filterPolicy(job.bookId)).version !=
                snapshot.filterVersion) {
          throw StateError('解析依据已变化，请重新准备');
        }
        final packet = await sources
            .packets(snapshot, AnalysisScan(), from: segment.start)
            .first;
        if (packet.source.end != segment.end ||
            sha256.convert(utf8.encode(packet.source.text)).toString() !=
                segment.hash) {
          throw StateError('解析分段与原文不一致');
        }
        if (job.mode == 'asRead' && !await _fullyRead(packet)) {
          await store.updateAnalysisSegment(segment.id, 'pending');
          continue;
        }
        if (!_permission) break;
        await _runPacket(job, segment, packet);
        job = (await store.analysisJob(job.id))!;
      }
    } catch (error) {
      _permission = false;
      notice = '$error';
      busy = false;
      if (activeJobId != null) {
        final job = await store.analysisJob(activeJobId!);
        if (job != null && job.status != 'stale') {
          await store.updateAnalysisJob(
            job.id,
            'paused',
            error: notice.substring(0, math.min(notice.length, 2000)),
          );
        }
      }
    } finally {
      _pumping = false;
      _request = null;
      if (!_permission) {
        busy = false;
        final id = activeJobId;
        if (id != null) {
          final job = await store.analysisJob(id);
          if (job != null && ['running', 'waiting'].contains(job.status)) {
            await store.updateAnalysisJob(id, 'paused');
          }
        }
      }
      changed();
      if (_asRead && _permission) _readDirty = true;
      _updateReadGate();
    }
  }

  Future<void> _runPacket(
    StoredAnalysisJob job,
    StoredAnalysisSegment segment,
    AnalysisPacket packet,
  ) async {
    final settings = await repository.settings(job.bookId);
    final original = await repository.profileForTask(settings, AiTask.analysis);
    final profile = ApiProfile.fromJson({
      ...original.toJson(),
      'maxTokens': math.min(original.maxTokens, 2048),
    });
    final credential = await captureCredential(
      vault,
      profile.credentialStorageId,
    );
    final key = credential.key;
    if (key == null || key.trim().isEmpty) throw StateError('解析 API 密钥不可用');
    final messages = analysisMessages(packet, focus: job.focus);
    String requestHash(ApiProfile transport) => sha256
        .convert(
          utf8.encode(
            jsonEncode({
              'messages': messages,
              'profile': transport.requestIdentity(),
            }),
          ),
        )
        .toString();
    final hash = requestHash(profile);
    final output = await store.createAnalysisOutput(
      segment.id,
      hash,
      analysisProof(packet),
      profile.requestIdentity(),
      {'focus': job.focus},
    );
    final request = _request = UsageTrackedRequest(
      withBookFallback(
        _requestFactory(),
        createRequest: _requestFactory,
        repository: repository,
        vault: vault,
        bookId: job.bookId,
        settings: settings,
      ),
      store: store,
      bookId: job.bookId,
      task: AiTask.analysis,
      coordinator: coordinator,
      background: true,
      analysisJobId: job.id,
      authorizeAttempt: () async {
        if (job.tokenLimit > 0) {
          final total = await store.usageTotals(
            bookId: job.bookId,
            filter: AiUsageFilter(analysisJobId: job.id),
          );
          if (total.reportedTokens + total.estimatedTextMax >= job.tokenLimit) {
            throw const ChatFailure('本次解析 token 上限已达到，请调整后手动继续');
          }
        }
      },
      onNotice: (value) {
        notice = value;
        changed();
      },
    );
    request.beforeDispatch = () async {
      final revision = repository.dispatchRevision(job.bookId);
      final readEpoch = _readEpoch;
      await _guard(job, packet, request, original);
      await credential.requireCurrent();
      if (revision != repository.dispatchRevision(job.bookId)) {
        throw StateError('解析接口或设置在发送核验期间变化，请手动重试；未发送请求');
      }
      if (_disposed ||
          request.cancelled ||
          !_permission ||
          (job.mode == 'asRead' && readEpoch != _readEpoch)) {
        throw StateError('解析已暂停，未发送新请求');
      }
    };
    partial = '';
    int? usage;
    String? finish;
    var checkpoint = DateTime.now();
    var activeProfile = profile;
    try {
      // Reuse also needs the current source, preferences and run permission.
      // Creating the request object performs no transport or ledger operation.
      await _guard(job, packet, request, original);
      if (await store.reuseAnalysisOutput(output, hash)) {
        notice = '已复用相同原文和模型的解析资料，未请求 AI';
        changed();
        return;
      }
      await for (final event in request.stream(profile, key, messages)) {
        if (event.profile != null && !identical(event.profile, activeProfile)) {
          activeProfile = event.profile!;
          await store.customStatement(
            "UPDATE analysis_outputs SET input_hash=?,profile_json=? WHERE id=? AND status='running'",
            [
              requestHash(activeProfile),
              jsonEncode(activeProfile.requestIdentity()),
              output,
            ],
          );
        }
        if (partial.length + event.text.length > 24000) {
          throw const FormatException('解析输出过长，部分输出保留');
        }
        partial += event.text;
        usage = event.usage ?? usage;
        finish = event.finish ?? finish;
        if (DateTime.now().difference(checkpoint).inMilliseconds >= 500) {
          await store.checkpointAnalysisOutput(
            output,
            partial,
            'running',
            usage: usage,
          );
          checkpoint = DateTime.now();
          changed();
        }
      }
      if (request.cancelled || finish != 'stop') {
        throw StateError(request.cancelled ? '解析已暂停' : '接口未完整结束，请手动重试');
      }
      final material = ParsedMaterial.parse(partial, packet);
      // Scope and source can change while a response is streaming. Keep that
      // version, but do not apply its extracted facts after invalidation.
      final fresh = await store.analysisJob(job.id);
      if (fresh?.status == 'stale' ||
          (await store.analysisOptions(job.bookId)).revision != job.revision) {
        throw StateError('本段生成期间依据变化，输出保留但未应用');
      }
      await store.finishAnalysisOutput(output, partial, material.summary, [
        for (final f in material.facts) f.toJson(),
      ], usage: usage);
    } catch (error) {
      await store.checkpointAnalysisOutput(
        output,
        partial,
        request.cancelled ? 'paused' : 'failed',
        error: '$error'.substring(0, math.min('$error'.length, 2000)),
        usage: usage,
      );
      rethrow;
    } finally {
      request.cancel();
      _request = null;
      changed();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    unawaited(_cleanupSubscription.cancel());
    _readGate.dispose();
    _permission = false;
    _scan?.cancel();
    _request?.cancel();
    super.dispose();
  }
}
