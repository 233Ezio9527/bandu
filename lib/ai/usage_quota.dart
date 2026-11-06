import '../data/reader_store.dart';
import 'chat_client.dart';
import 'repository.dart';

import 'quota_policy.dart';

class AiQuotaCheck {
  const AiQuotaCheck(this.policy, this.totals);
  final AiQuotaPolicy policy;
  final AiUsageTotals totals;
  int get countedTokens => totals.reportedTokens + totals.estimatedTextMax;
  bool get reached => policy.enabled && countedTokens >= policy.limit;
  String get notice => !reached
      ? ''
      : '本书本轮额度 ${policy.limit} token 已达到：接口报告 ${totals.reportedTokens}，'
            '未知记录按本地文本估算 ${totals.estimatedTextMax} 计入。'
            '${policy.mode == AiQuotaMode.pause ? '后续请求已暂停，请调整额度或手动开始新一轮。' : '当前为仅提醒，仍可继续请求。'}';
}

Future<AiQuotaCheck> checkBookQuota(ReaderStore store, int bookId) async {
  final policy = await _logicalBookPolicy(store, bookId);
  return AiQuotaCheck(
    policy,
    await store.usageTotals(
      bookId: bookId,
      filter: AiUsageFilter(
        afterId: policy.afterAttemptId,
        includeBookVersions: true,
      ),
    ),
  );
}

Future<String> bookQuotaNotice(
  ReaderStore store,
  int bookId, {
  bool enforce = false,
}) async {
  final policy = await _logicalBookPolicy(store, bookId);
  if (!policy.enabled) return '';
  final check = AiQuotaCheck(
    policy,
    await store.usageTotals(
      bookId: bookId,
      filter: AiUsageFilter(
        afterId: policy.afterAttemptId,
        includeBookVersions: true,
      ),
    ),
  );
  if (enforce && check.reached && check.policy.mode == AiQuotaMode.pause) {
    throw ChatFailure(check.notice);
  }
  return check.notice;
}

Future<String> authorizeBookQuota(ReaderStore store, int bookId) =>
    bookQuotaNotice(store, bookId, enforce: true);

Future<AiQuotaPolicy> _logicalBookPolicy(ReaderStore store, int bookId) async =>
    (await AiRepository(store)
            .settings((await store.bookVersion(bookId)).currentBookId))
        .quota;
