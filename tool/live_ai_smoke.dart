import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/ai/chat_client.dart';
import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/core/text_blocks.dart';

/// Key arrives on stdin, never as a command-line argument or in a report.
Future<void> main() async {
  final key = (await stdin.transform(utf8.decoder).join()).trim();
  const profile = ApiProfile(
    id: 'live_test',
    name: 'DeepSeek',
    baseUrl: 'https://api.deepseek.com',
    model: 'deepseek-v4-flash',
    maxTokens: 256,
    retries: 0,
  );
  const source = SourceSelection(
    1,
    0,
    34,
    '小鹿看见河水上涨，便把树枝拖到岸边，招呼还在草地上玩耍的同伴先离开。',
  );
  final watch = Stopwatch()..start();
  var content = '', chunks = 0;
  int? usage, firstMs;
  String? finish;
  final report = <String, Object?>{
    'model': profile.model,
    'endpoint': profile.endpoint.toString(),
    'input': '原创虚构短句，无私人书籍文本',
  };
  try {
    await for (final event in ChatRequest().stream(
      profile,
      key,
      explanationMessages(source, const CompanionSettings(length: '简短')),
    )) {
      if (event.text.isNotEmpty) {
        firstMs ??= watch.elapsedMilliseconds;
        chunks++;
        content += event.text;
      }
      usage = event.usage ?? usage;
      finish = event.finish ?? finish;
    }
    report.addAll({
      'success': true,
      'textChunks': chunks,
      'firstTextMs': firstMs,
      'durationMs': watch.elapsedMilliseconds,
      'usage': usage,
      'finish': finish,
      'content': content,
    });
  } catch (e) {
    report.addAll({
      'success': false,
      'error': e is ChatFailure ? e.message : '本地测试错误',
      'textChunks': chunks,
      'partial': content,
    });
    exitCode = 1;
  }
  final file = File('artifacts/ai-live-v05.json');
  await file.parent.create(recursive: true);
  await file.writeAsString(const JsonEncoder.withIndent('  ').convert(report));
  stdout.writeln(jsonEncode(report));
}
