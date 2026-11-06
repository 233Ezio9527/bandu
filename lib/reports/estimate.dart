import '../analysis/estimate.dart';
import '../ai/pricing.dart';

class ReportEstimate {
  const ReportEstimate({
    required this.requests,
    required this.nodes,
    required this.complete,
    required this.unknownChildren,
    required this.input,
    required this.output,
    required this.outputLimit,
    required this.profileId,
    required this.model,
    required this.created,
    this.pricing,
  });
  final int requests, nodes, complete, unknownChildren, outputLimit;
  final TokenEstimate input, output;
  final String profileId, model, created;
  final ApiPricing? pricing;
  TokenEstimate get total => input + output;
  ApproximateCost? get approximateCost => pricing?.estimate(
    inputLow: input.low,
    inputHigh: input.high,
    outputLow: output.low,
    outputHigh: output.high,
  );
  Map<String, Object?> toJson() => {
    'requests': requests,
    'nodes': nodes,
    'complete': complete,
    'unknownChildren': unknownChildren,
    'input': input.toJson(),
    'output': output.toJson(),
    'total': total.toJson(),
    'outputLimit': outputLimit,
    'profileId': profileId,
    'model': model,
    'created': created,
    'method': 'generic-utf8-text-range-v1',
    'exactTokenizer': false,
    'scope': 'Remaining report requests; every level repeats its system/task/focus prompts and serialized input. Future child reports use a conservative text-payload range. Extra retries/fallback are additional.',
    if (pricing != null) 'pricing': pricing!.toJson(),
  };
}
