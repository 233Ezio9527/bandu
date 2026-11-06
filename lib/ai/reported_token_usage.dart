/// Provider-reported prompt/completion counts. Missing, negative, fractional or
/// oversized values stay unknown; cache counts are a subset of prompt tokens.
/// These fields are not a provider bill or a locally inferred tokenization.
class ReportedTokenUsage {
  const ReportedTokenUsage({this.input, this.output, this.cachedInput});
  final int? input, output, cachedInput;
  bool get hasAny => input != null || output != null || cachedInput != null;
  static int? _count(dynamic value) =>
      value is int && value >= 0 && value <= 1000000000000 ? value : null;
  factory ReportedTokenUsage.fromJson(dynamic value) {
    if (value is! Map) return const ReportedTokenUsage();
    final input = _count(value['prompt_tokens']),
        output = _count(value['completion_tokens']);
    final details = value['prompt_tokens_details'];
    final rawCached =
        _count(value['prompt_cache_hit_tokens']) ??
        (details is Map ? _count(details['cached_tokens']) : null);
    return ReportedTokenUsage(
      input: input,
      output: output,
      cachedInput: input != null && rawCached != null && rawCached <= input
          ? rawCached
          : null,
    );
  }
  Map<String, Object?> toJson() => {
    'input': input,
    'output': output,
    'cachedInput': cachedInput,
  };
}
