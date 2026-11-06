import 'dart:convert';
import 'dart:math';

import '../data/reader_store.dart';
import 'chat_client.dart';
import 'models.dart';
import 'task_routes.dart';
import 'usage_quota.dart';
import 'work_coordinator.dart';

/// One logical call, one append-only row for each transport attempt. The ledger
/// stores byte counts and API metadata, never prompts, output bodies or keys.
class UsageTrackedRequest extends ChatRequest {
  UsageTrackedRequest(
    this.inner, {
    required this.store,
    required this.bookId,
    required this.task,
    this.onNotice,
    this.coordinator,
    this.background = false,
    this.analysisJobId,
    this.reportId,
    this.authorizeAttempt,
  });
  final ChatRequest inner;
  final ReaderStore store;
  final int? bookId;
  final AiTask task;
  final void Function(String)? onNotice;
  final AiWorkCoordinator? coordinator;
  final bool background;
  final int? analysisJobId;
  final int? reportId;
  final Future<void> Function()? authorizeAttempt;
  bool _started = false;
  @override
  void cancel() {
    super.cancel();
    inner.cancel();
  }

  @override
  Stream<ChatEvent> stream(
    ApiProfile profile,
    String key,
    List<Map<String, String>> messages, {
    Uri? testEndpoint,
  }) async* {
    if (_started) throw StateError('每个用量跟踪请求只能执行一次');
    _started = true;
    if (cancelled) return;
    final inputBytes = messages.fold<int>(
      0,
      (sum, message) => sum + utf8.encode(message['content'] ?? '').length,
    );
    final callId =
        '${DateTime.now().microsecondsSinceEpoch}-${Random.secure().nextInt(0x7fffffff).toRadixString(16)}';
    var attempt = 1, outputBytes = 0;
    var previousReported = 0;
    var previousKnown = false;
    int? row, reported, reportedInput, reportedOutput, reportedCachedInput;
    var state = 'cancelled';
    var checkpoint = DateTime.now();
    var previousNotice = '';
    void notice(String value) {
      if (value.isNotEmpty && value != previousNotice) {
        previousNotice = value;
        onNotice?.call(value);
      }
    }

    var activeProfile = profile;
    Future<int> begin(int ordinal) => store.beginUsageAttempt(
      bookId: bookId,
      callId: callId,
      attempt: ordinal,
      task: task.name,
      profileId: activeProfile.id,
      profileName: activeProfile.name,
      model: activeProfile.model,
      inputBytes: inputBytes,
      messageCount: messages.length,
      outputLimit: activeProfile.maxTokens,
      analysisJobId: analysisJobId,
      reportId: reportId,
      pricing: activeProfile.matchingPricing,
    );
    AiWorkLease? lease;
    try {
      lease = await coordinator?.acquire(
        background: background,
        cancelled: whenCancelled,
      );
      if (cancelled) return;
      if (bookId != null) {
        notice(await authorizeBookQuota(store, bookId!));
      }
      if (cancelled) return;
      await authorizeAttempt?.call();
      if (beforeDispatch != null) await beforeDispatch!();
      if (cancelled) return;
      row = await begin(attempt);
      if (cancelled) {
        state = 'cancelled';
        return;
      }
      if (beforeDispatch != null) await beforeDispatch!();
      if (cancelled) return;
      final inheritedGuard = inner.beforeDispatch;
      inner.beforeDispatch = () async {
        if (inheritedGuard != null) await inheritedGuard();
        if (beforeDispatch != null) await beforeDispatch!();
      };
      await for (final event in inner.stream(
        profile,
        key,
        messages,
        testEndpoint: testEndpoint,
      )) {
        if (cancelled) {
          state = 'cancelled';
          break;
        }
        if (event.attempt != attempt) {
          if (event.attempt != attempt + 1) throw const ChatFailure('接口重试序号异常');
          await store.updateUsageAttempt(
            row!,
            outputBytes: outputBytes,
            reportedTotal: reported,
            reportedInput: reportedInput,
            reportedOutput: reportedOutput,
            reportedCachedInput: reportedCachedInput,
            state: 'retried',
          );
          if (reported != null) {
            previousReported += reported;
            previousKnown = true;
          }
          attempt = event.attempt;
          activeProfile = event.profile ?? activeProfile;
          activeProfile.validate();
          outputBytes = 0;
          reported = null;
          reportedInput = reportedOutput = reportedCachedInput = null;
          // The transport yields its attempt event before opening a socket.
          // Recheck persisted settings and accumulated usage before retrying.
          row = null;
          if (bookId != null) {
            notice(await authorizeBookQuota(store, bookId!));
          }
          if (cancelled) break;
          await authorizeAttempt?.call();
          if (beforeDispatch != null) await beforeDispatch!();
          if (cancelled) break;
          row = await begin(attempt);
          if (beforeDispatch != null) await beforeDispatch!();
          if (cancelled) {
            state = 'cancelled';
            break;
          }
        }
        if (event.profile != null &&
            !identical(event.profile, activeProfile) &&
            jsonEncode(event.profile!.toJson()) !=
                jsonEncode(activeProfile.toJson())) {
          throw const ChatFailure('接口切换缺少新的请求序号');
        }
        if (event.notice.isNotEmpty) notice(event.notice);
        outputBytes += utf8.encode(event.text).length;
        final total = event.usage;
        if (total != null && total >= 0 && total <= 1000000000000) {
          reported = reported == null || total > reported ? total : reported;
        }
        int? mergeCount(int? previous, int? incoming) =>
            incoming == null || incoming < 0 || incoming > 1000000000000
            ? previous
            : previous == null || incoming > previous
            ? incoming
            : previous;
        reportedInput = mergeCount(reportedInput, event.tokenUsage.input);
        reportedOutput = mergeCount(reportedOutput, event.tokenUsage.output);
        final cached = event.tokenUsage.cachedInput;
        if (cached != null &&
            reportedInput != null &&
            cached <= reportedInput) {
          reportedCachedInput = mergeCount(reportedCachedInput, cached);
        }
        if (event.tokenUsage.hasAny ||
            total != null ||
            DateTime.now().difference(checkpoint).inMilliseconds >= 500) {
          await store.updateUsageAttempt(
            row!,
            outputBytes: outputBytes,
            reportedTotal: reported,
            reportedInput: reportedInput,
            reportedOutput: reportedOutput,
            reportedCachedInput: reportedCachedInput,
          );
          checkpoint = DateTime.now();
        }
        yield ChatEvent(
          profile: activeProfile,
          notice: event.notice,
          text: event.text,
          finish: event.finish,
          tokenUsage: event.tokenUsage,
          attempt: event.attempt,
          usage: reported != null || previousKnown
              ? previousReported + (reported ?? 0)
              : null,
        );
      }
      state = cancelled || inner.cancelled ? 'cancelled' : 'complete';
    } catch (_) {
      state = 'failed';
      rethrow;
    } finally {
      try {
        if (row != null) {
          await store.updateUsageAttempt(
            row,
            outputBytes: outputBytes,
            reportedTotal: reported,
            reportedInput: reportedInput,
            reportedOutput: reportedOutput,
            reportedCachedInput: reportedCachedInput,
            state: cancelled || inner.cancelled ? 'cancelled' : state,
          );
          if (bookId != null && onNotice != null) {
            notice(await bookQuotaNotice(store, bookId!));
          }
        }
      } finally {
        inner.cancel();
        lease?.release();
      }
    }
  }
}
