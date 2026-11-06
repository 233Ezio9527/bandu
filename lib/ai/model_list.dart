import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'models.dart';

class AvailableModel {
  const AvailableModel(this.id, {this.name = '', this.owner = ''});
  final String id, name, owner;
}

class ModelListFailure implements Exception {
  const ModelListFailure(this.message);
  final String message;
  @override
  String toString() => message;
}

Uri modelListEndpoint(ApiProfile profile) {
  final endpoint = profile.endpoint;
  return endpoint.replace(
    path:
        '${endpoint.path.substring(0, endpoint.path.length - '/chat/completions'.length)}/models',
  );
}

/// Explicit metadata lookup only. No book text, redirects, provider-body errors
/// or automatic retries. Keep response bytes and rendered model rows bounded.
class ModelListRequest {
  static const maxBytes = 1024 * 1024, maxModels = 1000;
  bool cancelled = false;
  Future<void> Function()? beforeDispatch;
  final _cancelled = Completer<void>();
  HttpClient? _client;
  HttpClientRequest? _request;
  void cancel() {
    if (cancelled) return;
    cancelled = true;
    _cancelled.complete();
    _request?.abort();
    _client?.close(force: true);
  }

  Future<List<AvailableModel>> fetch(
    ApiProfile profile,
    String key, {
    Uri? testEndpoint,
  }) async {
    profile.validate();
    if (key.trim().isEmpty) throw const ModelListFailure('请先填写 API 密钥');
    try {
      return await Future.any([
        _read(profile, key, testEndpoint),
        _cancelled.future.then<List<AvailableModel>>(
          (_) => throw const ModelListFailure('已取消获取模型列表'),
        ),
      ]).timeout(Duration(seconds: profile.timeoutSeconds));
    } on TimeoutException {
      cancel();
      throw const ModelListFailure('模型列表请求超时，可继续手填模型');
    } on ModelListFailure {
      rethrow;
    } catch (_) {
      throw ModelListFailure(
        cancelled ? '已取消获取模型列表' : '模型列表获取失败，请检查接口设置；仍可手填模型',
      );
    } finally {
      _request?.abort();
      _client?.close(force: true);
    }
  }

  Future<List<AvailableModel>> _read(
    ApiProfile profile,
    String key,
    Uri? testEndpoint,
  ) async {
    if (cancelled) throw const ModelListFailure('已取消获取模型列表');
    _client = HttpClient()..connectionTimeout = const Duration(seconds: 15);
    _request = await _client!.getUrl(
      testEndpoint ?? modelListEndpoint(profile),
    );
    if (cancelled) throw const ModelListFailure('已取消获取模型列表');
    await beforeDispatch?.call();
    if (cancelled) throw const ModelListFailure('已取消获取模型列表');
    _request!.followRedirects = false;
    _request!.headers.set(HttpHeaders.authorizationHeader, 'Bearer $key');
    _request!.headers.set(HttpHeaders.acceptHeader, 'application/json');
    final response = await _request!.close();
    if (response.statusCode != 200) {
      throw ModelListFailure('模型列表请求失败（HTTP ${response.statusCode}），可继续手填模型');
    }
    if (response.contentLength > maxBytes) {
      throw const ModelListFailure('模型列表过大，请手填模型');
    }
    final bytes = BytesBuilder(copy: false);
    await for (final chunk in response) {
      if (cancelled) throw const ModelListFailure('已取消获取模型列表');
      if (bytes.length + chunk.length > maxBytes) {
        throw const ModelListFailure('模型列表过大，请手填模型');
      }
      bytes.add(chunk);
    }
    final dynamic value;
    try {
      value = jsonDecode(utf8.decode(bytes.takeBytes()));
    } catch (_) {
      throw const ModelListFailure('接口未返回可识别的模型列表，可继续手填模型');
    }
    if (value is! Map ||
        value['data'] is! List ||
        (value['data'] as List).length > maxModels) {
      throw const ModelListFailure('接口未返回可识别的模型列表，可继续手填模型');
    }
    final models = <String, AvailableModel>{};
    bool valid(String text, int limit) =>
        text.isNotEmpty &&
        text.length <= limit &&
        !RegExp(r'[\x00-\x1f\x7f]').hasMatch(text) &&
        text != key &&
        !(key.length >= 12 && text.contains(key));
    for (final row in value['data'] as List) {
      if (row is! Map || row['id'] is! String) {
        throw const ModelListFailure('模型列表格式无效，可继续手填模型');
      }
      final id = (row['id'] as String).trim();
      final name = row['name'] is String ? (row['name'] as String).trim() : '';
      final owner = row['owned_by'] is String
          ? (row['owned_by'] as String).trim()
          : '';
      if (!valid(id, 200) ||
          (name.isNotEmpty && !valid(name, 120)) ||
          (owner.isNotEmpty && !valid(owner, 100))) {
        throw const ModelListFailure('模型列表格式无效，可继续手填模型');
      }
      models.putIfAbsent(
        id,
        () => AvailableModel(id, name: name, owner: owner),
      );
    }
    return models.values.toList()..sort((a, b) => a.id.compareTo(b.id));
  }
}
