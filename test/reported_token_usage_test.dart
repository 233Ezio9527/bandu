import 'dart:convert';

import 'package:bandu_reader/ai/chat_client.dart';
import 'package:bandu_reader/ai/reported_token_usage.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('provider cache statistics stay a subset of reported input', () {
    expect(
      ReportedTokenUsage.fromJson({
        'prompt_tokens': 100,
        'completion_tokens': 20,
        'prompt_cache_hit_tokens': 80,
      }).toJson(),
      {'input': 100, 'output': 20, 'cachedInput': 80},
    );
    expect(
      ReportedTokenUsage.fromJson({
        'prompt_tokens': 100,
        'prompt_tokens_details': {'cached_tokens': 100},
      }).cachedInput,
      100,
    );
    for (final invalid in [null, -1, 0.5, '12', true, 1000000000001]) {
      final value = ReportedTokenUsage.fromJson({
        'prompt_tokens': invalid,
        'completion_tokens': invalid,
        'prompt_cache_hit_tokens': invalid,
      });
      expect(value.hasAny, false);
    }
    expect(
      ReportedTokenUsage.fromJson({'prompt_cache_hit_tokens': 2}).hasAny,
      false,
    );
    expect(
      ReportedTokenUsage.fromJson({
        'prompt_tokens': 1,
        'prompt_cache_hit_tokens': 2,
      }).cachedInput,
      isNull,
    );
    expect(
      ReportedTokenUsage.fromJson({'prompt_tokens': 0, 'completion_tokens': 0})
          .hasAny,
      true,
    );
  });
  test(
    'SSE usage-only events preserve splits without inventing a missing total',
    () async {
      final data =
          'data: ${jsonEncode({
            'choices': [],
            'usage': {
              'prompt_tokens': 100,
              'completion_tokens': 20,
              'prompt_tokens_details': {'cached_tokens': 60},
            },
          })}\n\n';
      final events = await decodeChatSse(Stream.value(utf8.encode(data)))
          .toList();
      expect(events.single.usage, isNull);
      expect(events.single.tokenUsage.toJson(), {
        'input': 100,
        'output': 20,
        'cachedInput': 60,
      });
    },
  );
}
