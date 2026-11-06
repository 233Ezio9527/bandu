import 'dart:math' as math;

import 'chat_client.dart';
import 'key_vault.dart';
import 'models.dart';
import 'repository.dart';
import 'dispatch_profile.dart';

/// Keep the existing request entirely unchanged when switching is disabled.
ChatRequest withBookFallback(
  ChatRequest primary, {
  required ChatRequest Function() createRequest,
  required AiRepository repository,
  required KeyVault vault,
  required int bookId,
  required CompanionSettings settings,
}) => settings.fallbackProfileId == null
    ? primary
    : FallbackChatRequest(
        primary,
        createRequest: createRequest,
        repository: repository,
        vault: vault,
        bookId: bookId,
        configuredProfileId: settings.fallbackProfileId!,
      );

/// At most three transport dispatches for one logical task, including its
/// optional backup. A switch reserves one dispatch by limiting primary retries.
/// The caller's source guard and the usage ledger still govern each dispatch.
class FallbackChatRequest extends ChatRequest {
  FallbackChatRequest(
    this.primary, {
    required this.createRequest,
    required this.repository,
    required this.vault,
    required this.bookId,
    required this.configuredProfileId,
  });
  final ChatRequest primary;
  final ChatRequest Function() createRequest;
  final AiRepository repository;
  final KeyVault vault;
  final int bookId;
  final String configuredProfileId;
  ChatRequest? _active;
  bool _started = false;
  int _dispatches = 0;
  ApiProfile? _backupSnapshot;
  CapturedCredential? _backupCredential;

  @override
  void cancel() {
    super.cancel();
    primary.cancel();
    _active?.cancel();
  }

  Future<void> _checkBackup() async {
    if ((await repository.settings(bookId)).fallbackProfileId !=
        configuredProfileId) {
      throw StateError('本书备用配置已变化，请手动重试');
    }
    final captured = _backupSnapshot;
    if (captured == null) throw StateError('备用接口快照缺失，未发送请求');
    await requireCurrentPoolProfile(repository, captured);
    await _backupCredential?.requireCurrent();
  }

  void _guard(ChatRequest request, {bool backup = false}) {
    _active = request;
    final inherited = request.beforeDispatch;
    request.beforeDispatch = () async {
      final revision = repository.dispatchRevision(bookId);
      if (inherited != null) await inherited();
      if (beforeDispatch != null) await beforeDispatch!();
      // The caller's source/quota checks can themselves await. Pool deletion
      // during those checks must still prevent the old cached-key dispatch.
      if (backup) await _checkBackup();
      if (revision != repository.dispatchRevision(bookId)) {
        throw StateError('接口或备用设置在发送核验期间变化，请手动重试；未发送请求');
      }
      if (cancelled || request.cancelled) return;
      // Count only the final successful guard immediately before the transport
      // opens a connection. Extra preflight checks and rejected guards consume
      // no dispatch, and a transport cannot reset the task budget on switching.
      if (_dispatches >= 3) {
        throw const ChatFailure('本次任务自动请求次数已达上限，请手动重试');
      }
      _dispatches++;
    };
  }

  @override
  Stream<ChatEvent> stream(
    ApiProfile profile,
    String key,
    List<Map<String, String>> messages, {
    Uri? testEndpoint,
  }) async* {
    if (_started) throw StateError('每个备用请求只能运行一次');
    _started = true;
    if (cancelled) return;
    profile.validate();
    var receivedText = false, lastAttempt = 1;
    // The configured snapshot remains unchanged for pool/credential checks and
    // usage events. Only the profile passed to the running transport is capped.
    final primaryExecution = configuredProfileId == profile.id
        ? profile
        : ApiProfile.fromJson({
            ...profile.toJson(),
            'retries': math.min(profile.retries, 1),
          });
    _guard(primary);
    try {
      await for (final event in primary.stream(
        primaryExecution,
        key,
        messages,
        testEndpoint: testEndpoint,
      )) {
        if (cancelled) return;
        lastAttempt = event.attempt;
        receivedText |= event.text.isNotEmpty;
        yield ChatEvent(
          text: event.text,
          usage: event.usage,
          finish: event.finish,
          attempt: event.attempt,
          tokenUsage: event.tokenUsage,
          profile: profile,
        );
      }
      return;
    } on ChatFailure catch (failure) {
      if (!failure.retryable ||
          receivedText ||
          cancelled ||
          primary.cancelled ||
          _dispatches >= 3 ||
          configuredProfileId == profile.id) {
        rethrow;
      }
    }
    if (beforeDispatch != null) await beforeDispatch!();
    if (cancelled) return;
    final current = await repository.settings(bookId);
    if (current.fallbackProfileId != configuredProfileId) {
      throw StateError('本书备用配置已变化，请手动重试');
    }
    final candidate = (await repository.profiles())
        .where((p) => p.id == configuredProfileId)
        .firstOrNull;
    if (candidate == null) throw StateError('本书备用接口已移除，请重新选择');
    candidate.validate();
    _backupSnapshot = candidate;
    final backup = ApiProfile.fromJson({
      ...candidate.toJson(),
      'maxTokens': math.min(candidate.maxTokens, profile.maxTokens),
    });
    final backupExecution = ApiProfile.fromJson({
      ...backup.toJson(),
      'retries': math.min(candidate.retries, 2 - _dispatches),
    });
    _backupCredential = await captureCredential(
      vault,
      backup.credentialStorageId,
    );
    final backupKey = _backupCredential!.key;
    if (cancelled) return;
    if (backupKey == null || backupKey.isEmpty) throw StateError('请填写备用接口的密钥');
    await _checkBackup();
    if (cancelled) return;
    final next = createRequest();
    _guard(next, backup: true);
    yield ChatEvent(
      attempt: lastAttempt + 1,
      profile: backup,
      notice: '已切换备用接口：${backup.name} · ${backup.model}',
    );
    if (beforeDispatch != null) await beforeDispatch!();
    if (cancelled) return;
    await for (final event in next.stream(
      backupExecution,
      backupKey,
      messages,
      testEndpoint: testEndpoint,
    )) {
      if (cancelled) return;
      yield ChatEvent(
        text: event.text,
        usage: event.usage,
        finish: event.finish,
        attempt: lastAttempt + event.attempt,
        tokenUsage: event.tokenUsage,
        profile: backup,
      );
    }
  }
}
