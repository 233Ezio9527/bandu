import 'dart:async';

import 'package:flutter/foundation.dart';

import '../core/text_blocks.dart';
import '../core/recall.dart';
import '../data/reader_store.dart';
import 'chat_client.dart';
import 'fallback_request.dart';
import 'key_vault.dart';
import 'models.dart';
import 'repository.dart';
import 'task_routes.dart';
import 'usage_tracked_request.dart';
import 'dispatch_profile.dart';
import 'work_coordinator.dart';

class CompanionSession extends ChangeNotifier {
  CompanionSession(
    this.repository,
    this.vault, {
    ChatRequest Function()? requestFactory,
    this.scopeProvider,
    this.scopeCheck,
    this.scopeRevision,
    this.recallSearch,
    this.available,
    this.coordinator,
  }) : _requestFactory = requestFactory ?? ChatRequest.new {
    _removals = repository.store.generatedRemovals.listen((removed) {
      final selected = current;
      if (selected != null && removed.contains(('explanation', selected.id))) {
        _request?.cancel();
        current = null;
        _changed();
      }
    });
  }
  final AiRepository repository;
  final KeyVault vault;
  final ChatRequest Function() _requestFactory;
  final SourceSelection? Function()? scopeProvider;
  final Future<bool> Function(SourceSelection, CompanionSettings)? scopeCheck;
  final Object? Function()? scopeRevision;
  final bool Function()? available;
  final AiWorkCoordinator? coordinator;
  final Future<RecallResults> Function(
    SourceSelection,
    CompanionSettings,
    String,
    bool Function(),
  )?
  recallSearch;
  ChatRequest? _request;
  AiExplanation? current;
  String quotaNotice = '';
  bool _busy = false, _draining = false;
  bool get busy => _busy || _draining || _submitting > 0;
  final List<AiExplanation> _queue = [];
  List<AiExplanation> get queued => List.unmodifiable(_queue);
  int _submitting = 0;
  int _epoch = 0;
  final Map<int, int> _sourceEpochs = {};
  int? _activeBookId;
  int _sourceEpoch(int id) => _sourceEpochs[id] ?? 0;
  bool _disposed = false, _paused = false;
  Timer? _notification;
  late final StreamSubscription<Set<(String, int)>> _removals;

  void _changed() {
    if (!_disposed) notifyListeners();
  }

  Future<void> stop({bool paused = false}) async {
    _paused = paused;
    _epoch++;
    _request?.cancel();
    final waiting = [..._queue];
    _queue.clear();
    for (final row in waiting) {
      await repository.save(row.update(status: 'paused', error: '队列已暂停，请手动重试'));
    }
    _changed();
  }

  /// Invalidate only this immutable source's pending work. Other books keep
  /// their queue entries and active output when a source update is imported.
  Future<void> pauseBook(int bookId) async {
    _sourceEpochs[bookId] = _sourceEpoch(bookId) + 1;
    if (_activeBookId == bookId) {
      _paused = true;
      _request?.cancel();
    }
    final waiting = _queue.where((r) => r.source.bookId == bookId).toList();
    _queue.removeWhere((r) => r.source.bookId == bookId);
    for (final row in waiting) {
      await repository.save(
        row.update(status: 'paused', error: '原书已请求更新，请核对原文后手动继续'),
      );
    }
    _changed();
  }

  Future<void> explain(
    SourceSelection source,
    CompanionSettings settings, {
    int? parentId,
    String recallQuery = '',
    bool Function()? canDispatch,
  }) async {
    final sourceEpoch = _sourceEpoch(source.bookId);
    if (busy || available?.call() == false) {
      throw StateError('请等待当前 AI 任务完成，或先停止生成');
    }
    if (parentId != null) {
      final previous = await repository.byId(parentId);
      if (sourceEpoch != _sourceEpoch(source.bookId)) {
        throw StateError('原文任务已暂停，请手动重试');
      }
      if (previous != null && !sameSource(previous.source, source)) {
        throw StateError('重新生成来源不匹配');
      }
      if (recallQuery.isEmpty && previous != null) {
        recallQuery = previous.recallQuery;
      }
      if (previous != null && previous.replyTo != null) {
        final anchor = await repository.byId(previous.replyTo!);
        if (sourceEpoch != _sourceEpoch(source.bookId)) {
          throw StateError('原文任务已暂停，请手动重试');
        }
        if (anchor == null) throw StateError('追问前文缺失');
        await followUp(anchor, previous.question, regenerates: previous.id);
        return;
      }
      if (previous?.wholeBookChat == true) {
        await chat(source, previous!.question, settings, parentId: previous.id);
        return;
      }
    }
    await _generate(
      source,
      settings,
      parentId: parentId,
      recallQuery: recallQuery,
      canDispatch: canDispatch,
      expectedSourceEpoch: sourceEpoch,
    );
  }

  Future<void> chat(
    SourceSelection source,
    String question,
    CompanionSettings settings, {
    int? parentId,
  }) async {
    final sourceEpoch = _sourceEpoch(source.bookId);
    if (busy || available?.call() == false) {
      throw StateError('请等待当前 AI 任务完成，或先停止生成');
    }
    if (question.trim().isEmpty || question.length > 2000) {
      throw StateError('请输入不超过 2000 字符的问题');
    }
    await checkScope(source, settings);
    await _generate(
      source,
      settings,
      parentId: parentId,
      wholeBookChat: true,
      question: question.trim(),
      recallQuery: question.trim(),
      expectedSourceEpoch: sourceEpoch,
    );
  }

  Future<void> _checkEvidence(
    SourceSelection source,
    CompanionSettings settings,
    List<SourceSelection> references,
  ) async {
    await repository.store.requireAiOriginalAllowed(source.bookId);
    for (final reference in references) {
      await repository.store.requireAiOriginalAllowed(reference.bookId);
    }
    if (!settings.strict) return;
    final revision = scopeRevision?.call();
    await checkScope(source, settings);
    for (final ref in references) {
      if (ref.bookId != source.bookId || ref.text.length > 2048) {
        throw StateError('资料来源异常');
      }
      final canonical = await repository.store.selection(
        ref.bookId,
        ref.start,
        ref.end,
      );
      if (canonical.text != ref.text) throw StateError('历史资料与原文不一致，请重新查找');
      await checkScope(ref, settings);
    }
    if (scopeRevision != null && revision != scopeRevision!.call()) {
      throw StateError('阅读范围已变化，请按新位置手动重试');
    }
  }

  Future<void> checkScope(
    SourceSelection source,
    CompanionSettings settings,
  ) async {
    await repository.store.requireAiOriginalAllowed(source.bookId);
    if (settings.strict) {
      if (scopeCheck != null) {
        if (await scopeCheck!(source, settings)) return;
        throw StateError(
          '严格防剧透：此话题原文超出当前允许范围。请回到对应位置阅读，或在本书设置中选择历史实际已读范围；未发送请求',
        );
      }
      final allowed = scopeProvider?.call();
      if (allowed == null || !sameSource(allowed, source)) {
        throw StateError('严格防剧透：请回到原文重新选中此话题的选文，再继续追问；打开旧历史不会扩大允许范围');
      }
    }
  }

  Future<AiExplanation> followUp(
    AiExplanation anchor,
    String question, {
    int? regenerates,
  }) async {
    if (available?.call() == false) throw StateError('请等待当前 AI 任务完成，或先停止生成');
    if (_queue.length + _submitting >= 8) throw StateError('追问队列已满，请等待或先停止');
    if (question.trim().isEmpty || question.length > 2000) {
      throw StateError('请输入不超过 2000 字符的追问');
    }
    _submitting++;
    final epoch = _epoch;
    final sourceEpoch = _sourceEpoch(anchor.source.bookId);
    try {
      final settings = await repository.settings(anchor.source.bookId);
      await checkScope(anchor.source, settings);
      final currentAnchor = await repository.byId(anchor.id);
      if (currentAnchor == null ||
          !sameSource(currentAnchor.source, anchor.source)) {
        throw StateError('话题记录已变化');
      }
      await repository.store.requireGeneratedAvailable(
        'explanation',
        anchor.id,
      );
      await repository.validateFilteredHistory(currentAnchor);
      if (settings.strict && !currentAnchor.settings.strict) {
        throw StateError('此分支含非严格模式历史，请从当前选文新建话题');
      }
      if (settings.strict) {
        await _checkEvidence(
          anchor.source,
          settings,
          await repository.provenanceFor(currentAnchor),
        );
      }
      final profile = await repository.profileForTask(
        settings,
        anchor.wholeBookChat ? AiTask.wholeBookChat : AiTask.followUp,
      );
      final value = await repository.create(
        anchor.source,
        profile,
        settings,
        parentId: regenerates,
        replyTo: anchor.id,
        question: question,
        status: 'queued',
      );
      if (_disposed ||
          epoch != _epoch ||
          sourceEpoch != _sourceEpoch(anchor.source.bookId)) {
        await repository.save(
          value.update(status: 'paused', error: '页面已关闭，请手动重试'),
        );
        return value;
      }
      _queue.add(value);
      _changed();
      unawaited(_drain());
      return value;
    } finally {
      _submitting--;
    }
  }

  Future<void> _drain() async {
    if (_draining || _busy || _disposed) return;
    _draining = true;
    try {
      while (_queue.isNotEmpty && !_disposed) {
        var row = _queue.removeAt(0);
        final epoch = _epoch;
        final sourceEpoch = _sourceEpoch(row.source.bookId);
        try {
          final settings = await repository.settings(row.source.bookId);
          await checkScope(row.source, settings);
          final anchor = await repository.byId(row.replyTo!);
          if (anchor == null) throw StateError('前文记录缺失');
          final context = await repository.contextFor(
            anchor,
            settings,
            row.question,
          );
          if (epoch != _epoch ||
              sourceEpoch != _sourceEpoch(row.source.bookId)) {
            await repository.save(
              row.update(status: 'paused', error: '任务已暂停，请手动重试'),
            );
            continue;
          }
          row = row.update(
            settings: settings,
            contextIds: context.ids,
            contextTruncated: context.truncated,
          );
          await _generate(
            row.source,
            settings,
            existing: row,
            context: context,
            expectedSourceEpoch: sourceEpoch,
          );
        } catch (e) {
          row = row.update(
            status: 'paused',
            error: e is StateError ? e.message.toString() : '追问未启动，请手动重试',
          );
          await repository.save(row);
          current = row;
          _changed();
        }
      }
    } finally {
      _draining = false;
      _changed();
    }
  }

  Future<void> _generate(
    SourceSelection source,
    CompanionSettings settings, {
    int? parentId,
    AiExplanation? existing,
    ConversationContext? context,
    String recallQuery = '',
    bool Function()? canDispatch,
    bool wholeBookChat = false,
    String question = '',
    required int expectedSourceEpoch,
  }) async {
    if (expectedSourceEpoch != _sourceEpoch(source.bookId)) {
      throw StateError('原文任务已暂停，请手动重试');
    }
    if (_busy || available?.call() == false) throw StateError('已有 AI 请求正在生成');
    wholeBookChat = existing?.wholeBookChat ?? wholeBookChat;
    final task = wholeBookChat
        ? AiTask.wholeBookChat
        : existing?.replyTo != null
        ? AiTask.followUp
        : AiTask.explanation;
    _busy = true;
    _activeBookId = source.bookId;
    current = null;
    _paused = false;
    quotaNotice = '';
    final request = UsageTrackedRequest(
      withBookFallback(
        _requestFactory(),
        createRequest: _requestFactory,
        repository: repository,
        vault: vault,
        bookId: source.bookId,
        settings: settings,
      ),
      store: repository.store,
      bookId: source.bookId,
      task: task,
      coordinator: coordinator,
      onNotice: (notice) {
        quotaNotice = notice;
        _changed();
      },
    );
    _request = request;
    _changed();
    AiExplanation? value = existing;
    try {
      await repository.store.requireAiOriginalAllowed(source.bookId);
      source = await repository.store.projectSource(source);
      if (source.displayText.trim().isEmpty) {
        throw StateError('选文已全部过滤，请选择其他原文');
      }
      final filterVersion = (await repository.store.filterPolicy(source.bookId))
          .version;
      final profile = await repository.profileForTask(settings, task);
      final credential = await captureCredential(
        vault,
        profile.credentialStorageId,
      );
      final key = credential.key;
      await requireCurrentTaskProfile(repository, source.bookId, task, profile);
      if (canDispatch?.call() == false) {
        throw StateError('自动伴读已暂停或阅读范围已变化，请手动继续');
      }
      if (key == null || key.isEmpty) throw StateError('请在 API 池填写此接口的密钥');
      if (existing != null) {
        final latest = await repository.settings(source.bookId);
        if (latest.strict && !settings.strict) {
          throw StateError('防剧透设置已收紧，请按新设置重新提交追问');
        }
        await checkScope(source, latest);
      }
      if (existing == null && scopeCheck != null) {
        final latest = await repository.settings(source.bookId);
        if (latest.strict && !settings.strict) {
          throw StateError('防剧透设置已收紧，请重新提交');
        }
        await checkScope(source, latest);
      }
      final query = existing?.question.isNotEmpty == true
          ? existing!.question
          : recallQuery;
      final recall =
          settings.recall && recallSearch != null && !_request!.cancelled
          ? await recallSearch!(
              source,
              settings,
              query,
              () => _disposed || (_request?.cancelled ?? true),
            )
          : const RecallResults([], searched: false);
      if (_request!.cancelled) {
        value = value?.update(status: 'paused', error: '任务已暂停，请手动重试');
        return;
      }
      value =
          existing?.update(
            profile: profile,
            settings: settings,
            status: 'running',
            error: '',
          ) ??
          await repository.create(
            source,
            profile,
            settings,
            parentId: parentId,
            wholeBookChat: wholeBookChat,
            question: question,
          );
      value = value.update(
        recallSources: recall.sources,
        materials: recall.materials,
        recallQuery: query,
        recallSearched: recall.searched,
      );
      current = value;
      _changed();
      if (scopeCheck != null) {
        final latest = await repository.settings(source.bookId);
        if ((latest.strict && !settings.strict) ||
            latest.historicalRead != settings.historicalRead ||
            latest.recall != settings.recall) {
          throw StateError('防剧透设置已收紧，请重新提交');
        }
        final inherited = !latest.strict || existing?.replyTo == null
            ? <SourceSelection>[]
            : await repository.provenanceFor(
                (await repository.byId(existing!.replyTo!))!,
              );
        await _checkEvidence(source, latest, [
          ...recall.sources,
          if (latest.strict) ...inherited,
        ]);
      }
      if (_request!.cancelled) {
        value = value.update(status: 'paused', error: '任务已暂停，请手动重试');
        return;
      }
      var checkpoint = DateTime.now();
      String? finish;
      // Persist the precise evidence before contacting the API, including when
      // the stream fails before its first output/checkpoint.
      await repository.save(value);
      if (scopeCheck != null) {
        final latest = await repository.settings(source.bookId);
        if (latest.strict != settings.strict ||
            latest.historicalRead != settings.historicalRead ||
            latest.recall != settings.recall) {
          throw StateError('本书范围设置已变化，请手动重试');
        }
        final inherited = latest.strict && existing?.replyTo != null
            ? await repository.provenanceFor(
                (await repository.byId(existing!.replyTo!))!,
              )
            : <SourceSelection>[];
        await _checkEvidence(source, latest, [...recall.sources, ...inherited]);
      }
      if (_request!.cancelled) {
        value = value.update(status: 'paused', error: '任务已暂停，请手动重试');
        return;
      }
      request.beforeDispatch = () async {
        final revision = scopeRevision?.call();
        await repository.store.requireAiOriginalAllowed(source.bookId);
        for (final ref in recall.sources) {
          await repository.store.requireAiOriginalAllowed(ref.bookId);
        }
        for (final id in context?.ids ?? const <int>[]) {
          await repository.store.requireGeneratedAvailable('explanation', id);
        }
        if (scopeCheck != null) {
          final latest = await repository.settings(source.bookId);
          if (latest.strict != settings.strict ||
              latest.historicalRead != settings.historicalRead ||
              latest.recall != settings.recall) {
            throw StateError('本书范围设置已变化，请手动重试');
          }
          final parentId = existing?.replyTo;
          final anchor = parentId == null
              ? null
              : await repository.byId(parentId);
          if (parentId != null && anchor == null) throw StateError('历史依据缺失');
          final inherited = latest.strict && anchor != null
              ? await repository.provenanceFor(anchor)
              : <SourceSelection>[];
          await _checkEvidence(source, latest, [
            ...recall.sources,
            ...inherited,
          ]);
        }
        if ((await repository.store.filterPolicy(source.bookId)).version !=
            filterVersion) {
          throw StateError('过滤规则已变化，请按新内容手动重试');
        }
        if (existing?.replyTo != null) {
          final anchor = await repository.byId(existing!.replyTo!);
          if (anchor == null) throw StateError('历史依据缺失');
          await repository.validateFilteredHistory(anchor);
        }
        await requireCurrentTaskCredential(
          repository,
          source.bookId,
          task,
          profile,
          credential,
        );
        if (_disposed ||
            expectedSourceEpoch != _sourceEpoch(source.bookId) ||
            request.cancelled ||
            available?.call() == false ||
            canDispatch?.call() == false ||
            (scopeRevision != null && revision != scopeRevision!.call())) {
          throw StateError('任务许可或阅读范围已变化，请手动重试');
        }
      };
      await for (final event in _request!.stream(
        profile,
        key,
        attachRecall(
          context?.messages ??
              (wholeBookChat
                  ? bookChatMessages(source, settings, question)
                  : explanationMessages(source, settings, task: task)),
          value,
        ),
      )) {
        value = value!.update(
          profile: event.profile,
          content: value.content + event.text,
          usage: event.usage,
          attempts: event.attempt,
        );
        if (event.finish != null) finish = event.finish;
        current = value;
        _notification ??= Timer(const Duration(milliseconds: 40), () {
          _notification = null;
          _changed();
        });
        if (DateTime.now().difference(checkpoint).inMilliseconds >= 500) {
          await repository.save(value);
          checkpoint = DateTime.now();
        }
      }
      final cancelled = _request!.cancelled;
      value = value!.update(
        status: cancelled
            ? (_paused ? 'paused' : 'stopped')
            : finish == 'length'
            ? 'limited'
            : 'complete',
      );
    } catch (error) {
      if (value == null) rethrow;
      value = value.update(
        status: request.cancelled ? (_paused ? 'paused' : 'stopped') : 'failed',
        error: request.cancelled
            ? ''
            : error is ChatFailure
            ? error.message
            : error is StateError
            ? error.message.toString()
            : '本地保存或安全存储发生错误，旧输出保留',
      );
    } finally {
      try {
        if (value != null) {
          current = value;
          await repository.save(value);
        }
      } finally {
        _notification?.cancel();
        _notification = null;
        _request = null;
        _busy = false;
        _activeBookId = null;
        _changed();
        if (!_draining && !_disposed && _queue.isNotEmpty) unawaited(_drain());
      }
    }
  }

  @override
  void dispose() {
    _disposed = true;
    unawaited(_removals.cancel());
    unawaited(stop());
    _notification?.cancel();
    super.dispose();
  }
}
