import 'dart:convert';

import 'models.dart';
import 'key_vault.dart';
import 'repository.dart';
import 'task_routes.dart';

bool _sameRequest(ApiProfile left, ApiProfile right) =>
    jsonEncode(left.requestIdentity()) == jsonEncode(right.requestIdentity());

/// Profile/settings edits performed through any repository for this store bump
/// an in-memory epoch before their first write await. Checking it after the
/// credential filesystem await closes that last asynchronous mutation window.
Future<void> requireCurrentTaskCredential(
  AiRepository repository,
  int bookId,
  AiTask task,
  ApiProfile captured,
  CapturedCredential credential,
) async {
  final revision = repository.dispatchRevision(bookId);
  await requireCurrentTaskProfile(repository, bookId, task, captured);
  await credential.requireCurrent();
  if (revision != repository.dispatchRevision(bookId)) {
    throw StateError('接口或本书设置在发送核验期间变化，请手动重试；未发送请求');
  }
}

/// A queued request keeps its captured execution configuration. Pool edits may
/// affect the next user-started task, but must not silently replace this task
/// after a credential or transport-slot await. Pricing is saved separately and
/// is deliberately not part of the execution identity.
Future<void> requireCurrentTaskProfile(
  AiRepository repository,
  int bookId,
  AiTask task,
  ApiProfile captured,
) async {
  final settings = await repository.settings(bookId);
  final current = await repository.profileForTask(settings, task);
  if (!_sameRequest(current, captured)) {
    throw StateError('本书接口或模型配置已变化，请手动重试；未发送旧配置请求');
  }
}

/// A fallback is a pool profile rather than the primary task route. Recheck
/// the original, unclamped pool snapshot; its effective output limit may have
/// been lowered to the primary task's cap without editing that pool profile.
Future<void> requireCurrentPoolProfile(
  AiRepository repository,
  ApiProfile captured,
) async {
  final current = (await repository.profiles())
      .where((profile) => profile.id == captured.id)
      .firstOrNull;
  if (current == null) throw StateError('备用接口已移除，请重新选择后手动重试');
  if (!_sameRequest(current, captured)) {
    throw StateError('备用接口或模型配置已变化，请手动重试；未发送旧配置请求');
  }
}
