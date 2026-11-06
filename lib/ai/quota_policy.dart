enum AiQuotaMode { unlimited, warn, pause }

class AiQuotaPolicy {
  const AiQuotaPolicy({
    this.mode = AiQuotaMode.unlimited,
    this.limit = 0,
    this.afterAttemptId = 0,
  });
  final AiQuotaMode mode;
  final int limit, afterAttemptId;
  bool get enabled => mode != AiQuotaMode.unlimited && limit > 0;

  void validate() {
    if (limit < 0 ||
        limit > 1000000000000 ||
        afterAttemptId < 0 ||
        (mode != AiQuotaMode.unlimited && limit == 0)) {
      throw const FormatException('额度须为 1–1000000000000 的整数');
    }
  }

  Map<String, Object> toJson() => {
    'mode': mode.name,
    'limit': limit,
    'afterAttemptId': afterAttemptId,
  };
  factory AiQuotaPolicy.decode(dynamic value) {
    if (value == null) return const AiQuotaPolicy();
    if (value is! Map) throw const FormatException('额度设置无效');
    final mode = AiQuotaMode.values
        .where((m) => m.name == value['mode'])
        .firstOrNull;
    if (mode == null ||
        value['limit'] is! int ||
        value['afterAttemptId'] is! int) {
      throw const FormatException('额度设置无效');
    }
    final result = AiQuotaPolicy(
      mode: mode,
      limit: value['limit'] as int,
      afterAttemptId: value['afterAttemptId'] as int,
    );
    result.validate();
    return result;
  }
}
