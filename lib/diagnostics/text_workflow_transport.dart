// Synthetic diagnostic only. This module never opens a socket or HttpClient.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import '../ai/chat_client.dart';
import '../ai/key_vault.dart';
import '../ai/models.dart';

class TextWorkflowVault implements KeyVault {
  @override
  Future<String?> read(String id) async => id == 'text-workflow-v2'
      ? 'synthetic-offline-workflow-not-a-provider-key'
      : null;
  @override
  Future<void> write(String id, String value) async =>
      throw StateError('Synthetic workflow vault is read only');
  @override
  Future<void> delete(String id) async =>
      throw StateError('Synthetic workflow vault is read only');
}

class TextWorkflowTransport {
  TextWorkflowTransport(this.root);
  final Directory root;
  String? allowedTask;
  int factories = 0, dispatches = 0;
  final records = <Map<String, Object?>>[];
  TextWorkflowRequest? active;

  ChatRequest create() {
    final task = allowedTask;
    if (task == null || factories >= 2 || active?.finished == false) {
      throw StateError('Unexpected synthetic workflow request factory');
    }
    factories++;
    return active = TextWorkflowRequest(this, task);
  }

  Future<void> record(Map<String, Object?> value) async {
    final row = {
      'sequence': records.length,
      'utcMs': DateTime.now().toUtc().millisecondsSinceEpoch,
      ...value,
    };
    records.add(row);
    await File(
      '${root.path}/text-workflow-transport.jsonl',
    ).writeAsString('${jsonEncode(row)}\n', mode: FileMode.append, flush: true);
  }
}

class TextWorkflowRequest extends ChatRequest {
  TextWorkflowRequest(this.owner, this.task);
  final TextWorkflowTransport owner;
  final String task;
  final release = Completer<void>();
  final tailRelease = Completer<void>();
  bool started = false, finished = false;
  int chunks = 0, outputBytes = 0;

  @override
  Stream<ChatEvent> stream(
    ApiProfile profile,
    String key,
    List<Map<String, String>> messages, {
    Uri? testEndpoint,
  }) async* {
    if (testEndpoint != null ||
        profile.id != 'text-workflow-v2' ||
        profile.baseUrl != 'https://example.invalid' ||
        key != 'synthetic-offline-workflow-not-a-provider-key') {
      throw StateError('Unexpected synthetic transport identity');
    }
    yield const ChatEvent(attempt: 1);
    if (beforeDispatch != null) await beforeDispatch!();
    if (cancelled) return;
    owner.dispatches++;
    started = true;
    await owner.record({
      'event': 'dispatch',
      'task': task,
      'profile': profile.id,
      'model': profile.model,
      'messages': messages,
      'networkConnections': 0,
    });
    try {
      final input = task == 'explanation'
          ? File('${owner.root.path}/text-workflow-input/answer.md').openRead()
          : Stream<List<int>>.value(
              utf8.encode(
                '{"summary":"Synthetic controlled analysis; no external knowledge.","facts":[]}',
              ),
            );
      await for (final bytes in input) {
        if (cancelled) throw const ChatFailure('Synthetic request cancelled');
        final text = utf8.decode(bytes);
        chunks++;
        outputBytes += bytes.length;
        await owner.record({
          'event': 'chunk',
          'task': task,
          'chunk': chunks,
          'bytes': bytes.length,
          'sha256': sha256.convert(bytes).toString(),
          'cumulativeBytes': outputBytes,
        });
        yield ChatEvent(text: text);
        // Retain genuine asynchronous streaming while the mounted production
        // reader handles paging and typography. This is no network delay claim.
        await Future<void>.delayed(const Duration(milliseconds: 120));
        if (chunks == 1) {
          await Future.any([release.future, whenCancelled]);
        }
        if (task == 'explanation' && chunks == 8) {
          await Future.any([tailRelease.future, whenCancelled]);
        }
      }
      if (cancelled) throw const ChatFailure('Synthetic request cancelled');
      await owner.record({
        'event': 'complete',
        'task': task,
        'chunks': chunks,
        'outputBytes': outputBytes,
        'reportedSyntheticTokens': 29,
        'networkConnections': 0,
      });
      finished = true;
      yield const ChatEvent(usage: 29, finish: 'stop');
    } catch (error) {
      await owner.record({'event': 'failed', 'task': task, 'reason': '$error'});
      rethrow;
    }
  }
}
