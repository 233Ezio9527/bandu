import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'models.dart';
import 'reported_token_usage.dart';

class ChatFailure implements Exception {
  const ChatFailure(this.message, {this.retryable = false});
  final String message;
  final bool retryable;
  @override
  String toString() => message;
}

class ChatEvent {
  const ChatEvent({
    this.text = '',
    this.usage,
    this.finish,
    this.attempt = 1,
    this.tokenUsage = const ReportedTokenUsage(),
    this.profile,
    this.notice = '',
  });
  final String text;
  final int? usage;
  final String? finish;
  final int attempt;

  /// Client-selected transport snapshot, never a credential or provider payload.
  final ApiProfile? profile;
  final String notice;

  /// Raw usage for this transport attempt; retries do not silently combine it.
  final ReportedTokenUsage tokenUsage;
}

class ChatRequest {
  bool cancelled = false;
  Future<void> Function()? beforeDispatch;
  HttpClient? _client;
  HttpClientRequest? _request;
  Completer<bool>? _pendingMove;
  final _cancelled = Completer<void>();
  Future<void> get whenCancelled => _cancelled.future;
  void cancel() {
    if (cancelled) return;
    cancelled = true;
    _cancelled.complete();
    final pending = _pendingMove;
    if (pending != null && !pending.isCompleted) pending.complete(false);
    _request?.abort();
    _client?.close(force: true);
  }

  Future<void> _delay(Duration delay) =>
      Future.any([Future<void>.delayed(delay), _cancelled.future]);

  Future<bool> _next(StreamIterator<ChatEvent> iterator) {
    if (cancelled) return Future.value(false);
    final pending = Completer<bool>();
    _pendingMove = pending;
    try {
      unawaited(
        iterator.moveNext().then<void>(
          (value) {
            if (!pending.isCompleted) pending.complete(value);
          },
          onError: (Object error, StackTrace stack) {
            // Cancellation may have already released the caller. Still consume a
            // late read failure, without trying to complete the same Future twice.
            if (!pending.isCompleted) pending.completeError(error, stack);
          },
        ),
      );
    } catch (error, stack) {
      if (!pending.isCompleted) pending.completeError(error, stack);
    }
    return pending.future.whenComplete(() {
      if (identical(_pendingMove, pending)) _pendingMove = null;
    });
  }

  Stream<ChatEvent> stream(
    ApiProfile profile,
    String key,
    List<Map<String, String>> messages, {
    Uri? testEndpoint,
  }) async* {
    profile.validate();
    var received = false;
    for (var attempt = 1; attempt <= profile.retries + 1; attempt++) {
      if (cancelled) return;
      yield ChatEvent(attempt: attempt);
      if (beforeDispatch != null) await beforeDispatch!();
      if (cancelled) return;
      try {
        _client = HttpClient()..connectionTimeout = const Duration(seconds: 15);
        _request = await _client!
            .postUrl(testEndpoint ?? profile.endpoint)
            .timeout(Duration(seconds: profile.timeoutSeconds));
        if (cancelled) return;
        _request!.followRedirects = false;
        _request!.headers.contentType = ContentType.json;
        _request!.headers.set(HttpHeaders.authorizationHeader, 'Bearer $key');
        _request!.headers.set(HttpHeaders.acceptHeader, 'text/event-stream');
        final body = <String, Object?>{
          'model': profile.model,
          'messages': messages,
          'stream': true,
          'max_tokens': profile.maxTokens,
          if (profile.requestUsage) 'stream_options': {'include_usage': true},
        };
        // DeepSeek defaults to thinking; ordinary companion explanations use
        // non-thinking mode for latency and predictable output limits.
        if (profile.endpoint.host == 'api.deepseek.com') {
          body['thinking'] = {'type': 'disabled'};
        }
        _request!.add(utf8.encode(jsonEncode(body)));
        final response = await _request!.close().timeout(
          Duration(seconds: profile.timeoutSeconds),
        );
        if (response.statusCode != 200) {
          // Never display/log an arbitrary provider body: it may echo secrets.
          throw ChatFailure(
            switch (response.statusCode) {
              401 || 403 => '接口拒绝认证（${response.statusCode}），请检查密钥和权限',
              402 => '接口余额不足（402）',
              400 ||
              404 ||
              422 => '接口配置或模型不正确（${response.statusCode}），请检查 API 池',
              429 => '接口限流（429），请稍后再试',
              _ => '接口返回 HTTP ${response.statusCode}',
            },
            retryable: response.statusCode == 429 || response.statusCode >= 500,
          );
        }
        if (!(response.headers.contentType?.mimeType.contains('event-stream') ??
            false)) {
          throw const ChatFailure('接口没有返回 SSE 流，请检查接口地址和兼容性');
        }
        var done = false;
        String? finish;
        var totalOutput = 0;
        final iterator = StreamIterator(
          decodeChatSse(
            response.timeout(Duration(seconds: profile.timeoutSeconds)),
          ),
        );
        try {
          while (!cancelled && await _next(iterator)) {
            final event = iterator.current;
            if (cancelled) return;
            if (event.finish == '[DONE]') {
              done = true;
              break;
            }
            if (event.finish != null) finish = event.finish;
            if (event.text.isNotEmpty) received = true;
            totalOutput += event.text.length;
            if (totalOutput > 131072) {
              throw const ChatFailure('输出超过本地安全上限，已保留部分内容');
            }
            yield ChatEvent(
              text: event.text,
              usage: event.usage,
              tokenUsage: event.tokenUsage,
              finish: event.finish,
              attempt: attempt,
            );
          }
        } finally {
          await iterator.cancel();
        }
        if (!done || finish == null || !received) {
          throw const ChatFailure('流提前结束或没有解释文字，已保留部分内容');
        }
        return;
      } catch (error) {
        if (cancelled) return;
        final failure = error is ChatFailure
            ? error
            : error is TimeoutException
            ? const ChatFailure('接口响应超时', retryable: true)
            : error is SocketException || error is HttpException
            ? const ChatFailure('网络连接中断', retryable: true)
            : const ChatFailure('无法解析接口响应，请检查兼容性');
        if (received || !failure.retryable || attempt > profile.retries) {
          throw failure;
        }
      } finally {
        _request = null;
        _client?.close(force: true);
        _client = null;
      }
      await _delay(Duration(milliseconds: 500 * attempt));
    }
  }
}

/// Bounded UTF-8/SSE parser, including split code points, CRLF and multi-line data.
Stream<ChatEvent> decodeChatSse(Stream<List<int>> bytes) async* {
  var pending = '', data = '';
  ChatEvent? parse(String value) {
    if (value.trim() == '[DONE]') return const ChatEvent(finish: '[DONE]');
    if (value.trim().isEmpty) return null;
    final json = jsonDecode(value) as Map<String, dynamic>;
    if (json['error'] != null) throw const ChatFailure('接口在生成中返回错误');
    final choices = json['choices'] as List? ?? [];
    final first = choices.isEmpty
        ? null
        : choices.first as Map<String, dynamic>;
    final delta = first?['delta'] as Map<String, dynamic>?;
    final text = delta?['content'] ?? delta?['refusal'] ?? '';
    if (text is! String) throw const ChatFailure('暂不支持该接口的内容格式');
    final usage = json['usage'] as Map<String, dynamic>?;
    final rawTotal = usage?['total_tokens'];
    final reported =
        rawTotal is int && rawTotal >= 0 && rawTotal <= 1000000000000
        ? rawTotal
        : null;
    return ChatEvent(
      text: text,
      usage: reported,
      tokenUsage: ReportedTokenUsage.fromJson(usage),
      finish: first?['finish_reason'] as String?,
    );
  }

  await for (final chunk in bytes.transform(utf8.decoder)) {
    pending += chunk;
    if (pending.length > 262144) throw const ChatFailure('接口事件过大');
    while (pending.contains('\n')) {
      final index = pending.indexOf('\n');
      var line = pending.substring(0, index);
      pending = pending.substring(index + 1);
      if (line.endsWith('\r')) line = line.substring(0, line.length - 1);
      if (line.isEmpty) {
        final event = parse(data);
        data = '';
        if (event != null) yield event;
      } else if (line.startsWith('data:')) {
        var value = line.substring(5);
        if (value.startsWith(' ')) value = value.substring(1);
        data += '${data.isEmpty ? '' : '\n'}$value';
        if (data.length > 262144) throw const ChatFailure('接口事件过大');
      }
    }
  }
  // Incomplete final records are errors at the request layer (missing DONE).
}
