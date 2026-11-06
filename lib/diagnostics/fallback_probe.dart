// Owned synthetic-library diagnostics only; no network or user credentials.
import 'disposal_wait.dart';

import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';

import '../ai/chat_client.dart';
import '../ai/key_vault.dart';
import '../ai/models.dart';
import '../ai/repository.dart';
import '../ai/session.dart';
import '../core/text_blocks.dart';
import '../data/reader_store.dart';
import '../ui/ai_markdown.dart';
import '../ui/companion_topic.dart';
import '../ui/continuous_reader.dart';

class _SyntheticVault implements KeyVault {
  @override
  Future<String?> read(String id) async => 'synthetic-$id';
  @override
  Future<void> write(String id, String value) async =>
      throw StateError('No credential writes');
  @override
  Future<void> delete(String id) async =>
      throw StateError('No credential deletes');
}

class _NoNetworkRequest extends ChatRequest {
  _NoNetworkRequest(this.calls);
  final List<String> calls;
  @override
  Stream<ChatEvent> stream(
    ApiProfile profile,
    String key,
    List<Map<String, String>> messages, {
    Uri? testEndpoint,
  }) async* {
    yield const ChatEvent();
    if (beforeDispatch != null) await beforeDispatch!();
    if (cancelled) return;
    calls.add(profile.id);
    if (profile.id == 'primary') {
      throw const ChatFailure('Synthetic temporary failure', retryable: true);
    }
    yield ChatEvent(
      text: List.generate(
        80,
        (i) => '### 备用回答 $i\n\n银狐仍在等待。这是生成的 **内存样本**，不是书外资料，也没有提交给真实模型。',
      ).join('\n\n'),
    );
    yield const ChatEvent(finish: 'stop');
  }
}

Future<void> runFallbackProbe({
  required ReaderStore store,
  required Directory root,
  required Future<Element> Function(bool Function(Widget)) wait,
  required Future<void> Function(Duration) frames,
  required Future<void> Function(String) sample,
}) async {
  // A separate owned ledger keeps the large base fixture exactly comparable.
  final file = File('${root.path}/fallback-scratch.sqlite');
  if (await file.exists()) throw StateError('Fresh scratch database required');
  final beforeUsage = await store.usageTotals();
  final beforeSettings = jsonEncode(
    (await AiRepository(store).settings(1)).toJson(),
  );
  Future<String> ranges() async => jsonEncode([
    for (final row
        in await store
            .customSelect(
              'SELECT book_id,start,end FROM read_ranges ORDER BY book_id,start',
            )
            .get())
      row.data,
  ]);
  final beforeRanges = await ranges();
  final scratch = ReaderStore(file), calls = <String>[], outputUnits = <int>[];
  final repository = AiRepository(scratch);
  CompanionSession? session;
  try {
    final text = '银狐在桥边等候。' * 100;
    final book = await scratch.addBook(
      '合成备用接口样本',
      '${root.path}/generated-scratch.txt',
    );
    await scratch.addBlocks(book, [TextBlock(0, 0, text)]);
    await scratch.setState(book, 'ready');
    for (final id in ['primary', 'backup']) {
      await repository.saveProfile(
        ApiProfile(
          id: id,
          name: '合成$id',
          baseUrl: 'https://example.invalid/v1',
          model: id,
          retries: 0,
          maxTokens: id == 'primary' ? 2048 : 4096,
          isDefault: id == 'primary',
        ),
      );
    }
    const settings = CompanionSettings(
      profileId: 'primary',
      fallbackProfileId: 'backup',
      recall: false,
    );
    await repository.saveSettings(book, settings);
    session = CompanionSession(
      repository,
      _SyntheticVault(),
      scopeCheck: (source, _) async =>
          source.bookId == book &&
          source.start == 0 &&
          source.end == text.length,
      requestFactory: () => _NoNetworkRequest(calls),
    );
    final source = await scratch.selection(book, 0, text.length);
    for (var cycle = 0; cycle < 4; cycle++) {
      await session.explain(source, settings);
      final current = session.current!;
      if (current.status != 'complete' ||
          current.profile.id != 'backup' ||
          current.profile.maxTokens != 2048) {
        throw StateError('Fallback output or task cap differs');
      }
      outputUnits.add(current.content.length);
      final reader = await wait((w) => w is ContinuousReader),
          navigator = Navigator.of(reader);
      final closed = navigator.push<void>(
        MaterialPageRoute(
          builder: (_) => CompanionTopicPage(
            repository: repository,
            session: session!,
            initial: current,
            canDisplay: (_) async => true,
          ),
        ),
      );
      final page = await wait((w) => w is CompanionTopicPage);
      await wait((w) => w is AiMarkdown && w.data == current.content);
      await frames(const Duration(milliseconds: 350));
      await sample('fallback-topic-open-$cycle');
      Navigator.of(page).pop();
      await closed;
      await frames(const Duration(milliseconds: 450));
      var remaining = 0;
      void count(Element element) {
        if (element.widget is CompanionTopicPage) remaining++;
        element.visitChildren(count);
      }

      await waitForDiagnosticDisposal(
        root: navigator.context as Element,
        matches: (w) => w is CompanionTopicPage,
        frames: frames,
      );
      count(navigator.context as Element);
      if (remaining != 0) throw StateError('Fallback topic remains mounted');
      await sample('fallback-topic-closed-$cycle');
    }
    final afterUsage = await store.usageTotals();
    if (beforeUsage.attempts != afterUsage.attempts ||
        beforeUsage.reportedTokens != afterUsage.reportedTokens ||
        beforeSettings !=
            jsonEncode((await AiRepository(store).settings(1)).toJson()) ||
        beforeRanges != await ranges()) {
      throw StateError('Fallback probe changed base fixture');
    }
    if (calls.join(',') !=
        List.generate(4, (_) => 'primary,backup').join(',')) {
      throw StateError('Unexpected fallback calls');
    }
    await File('${root.path}/fallback-probe.json').writeAsString(
      jsonEncode({
        'synthetic': true,
        'realApiRequests': 0,
        'networkRequests': 0,
        'cycles': 4,
        'attempts': 8,
        'retainedVersions': 4,
        'actualProfile': 'backup',
        'taskOutputCap': 2048,
        'outputUnits': outputUnits,
        'mainLedgerPreserved': true,
        'mainSettingsPreserved': true,
        'mainReadRangesPreserved': true,
        'mountedPagesAfterClose': 0,
        'forcedGc': false,
        'limit': 'Separate owned scratch ledger; production session, fallback, Markdown and topic widgets; synthetic output with unknown provider usage.',
      }),
    );
  } finally {
    session?.dispose();
    await scratch.close();
  }
}
