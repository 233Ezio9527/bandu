// Synthetic-only Release probe; the normal entry never imports this module.
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';

import '../ai/chat_client.dart';
import '../ai/key_vault.dart';
import '../ai/models.dart';
import '../ai/repository.dart';
import '../data/reader_store.dart';
import '../ideas/repository.dart';
import '../ideas/session.dart';
import '../ideas/summary_context.dart';
import '../ui/epub_surface.dart';
import '../ui/idea_library.dart';
import 'disposal_wait.dart';
import 'history_scope_probe.dart';

class _LocalVault implements KeyVault {
  @override
  Future<String?> read(String id) async => 'synthetic-memory-047';
  @override
  Future<void> write(String id, String value) async =>
      throw StateError('Not used');
  @override
  Future<void> delete(String id) async => throw StateError('Not used');
}

class _LocalResponse extends ChatRequest {
  _LocalResponse(this.capture);
  final void Function(List<Map<String, String>>) capture;
  @override
  Stream<ChatEvent> stream(
    ApiProfile profile,
    String key,
    List<Map<String, String>> messages, {
    Uri? testEndpoint,
  }) async* {
    capture(messages);
    yield const ChatEvent(text: '### 合成归纳\n');
    yield ChatEvent(text: List.filled(20, '这只是合成假设，仍需证据。').join());
    yield const ChatEvent(usage: 20, finish: 'stop');
  }
}

Future<void> runSummaryFollowUpProbe({
  bool historyVisibility = false,
  required ReaderStore store,
  required Directory root,
  required Future<Element> Function(bool Function(Widget)) wait,
  required Future<void> Function(Duration) frames,
  required Future<void> Function(String) sample,
}) async {
  final books = await store.books();
  if (books.length != 1 ||
      books.single.units != 20000000 ||
      books.single.id != 1) {
    throw StateError('One synthetic large book required');
  }
  final source = File(books.single.path);
  final before = (await sha256.bind(source.openRead()).first).toString();
  final shelf = await wait(
    (w) => w is InkWell && w.key == const ValueKey('shelf-open-1'),
  );
  await sample('summary-follow-shelf-start');
  (shelf.widget as InkWell).onTap!();
  final reader = await wait((w) => w is EpubSurface);
  await sample('summary-follow-reader-open');
  final notes = IdeaRepository(store), ai = AiRepository(store);
  await ai.saveProfile(
    const ApiProfile(
      id: 'synthetic047',
      name: '合成离线接口',
      baseUrl: 'https://example.invalid',
      model: 'local-synthetic',
      isDefault: true,
    ),
  );
  final body = List.filled(600, '银狐的想法还需证据。').join();
  final raw = <Idea>[];
  for (var n = 0; n < 3; n++) {
    raw.add(await notes.add(1, '$body$n', ['假设']));
  }
  var localRequests = 0;
  final session = IdeaSession(
    notes,
    ai,
    _LocalVault(),
    checkSource: (_, _) async {},
    scopeRevision: () => 0,
    available: () => true,
    requestFactory: () => _LocalResponse((messages) {
      localRequests++;
      final data = jsonEncode(messages);
      if (!data.contains('严格防剧透') || !data.contains(body)) {
        throw StateError('Missing synthetic context');
      }
    }),
  );
  try {
    await session.summarize(1, raw.map((n) => n.id).toList());
    var parent = session.current!;
    final original = parent;
    await store.transaction(() async {
      for (var start = 0; start < 1000; start += 100) {
        await store.batch((batch) {
          for (var n = start; n < start + 100; n++) {
            batch.customStatement(
              'INSERT INTO idea_runs(book_id,kind,question,snapshot,settings,model,created,content,status) VALUES(1,?,?,?,?,?,?,?,?)',
              [
                'summary',
                '合成历史$n',
                original.snapshot,
                original.settings,
                'local-synthetic',
                'synthetic-$n',
                original.content,
                'complete',
              ],
            );
          }
        });
      }
    });
    await sample('summary-follow-history-seeded');
    final children = <int>[], edits = <int>[];
    for (var cycle = 0; cycle < 4; cycle++) {
      final edit = await store.saveSummaryEdit(
        parent.id,
        '${List.filled(30, '人工整理，保持假设。').join()}$cycle',
      );
      edits.add(edit.id);
      final question = '合成追问 $cycle';
      await notes.saveDraft(
        'summary:1',
        SummaryReplyDraft(
          question,
          parentId: parent.id,
          editId: edit.id,
        ).encode(),
      );
      final route = Navigator.of(reader).push<void>(
        MaterialPageRoute(
          builder: (_) =>
              IdeaHistoryPage(repository: notes, session: session, bookId: 1),
        ),
      );
      final page = await wait((w) => w is IdeaHistoryPage);
      final input = await wait(
        (w) =>
            w is TextField &&
            w.key == const ValueKey('idea-question') &&
            w.controller!.text == question,
      );
      await sample('summary-follow-page-open-$cycle');
      final field = input.widget as TextField;
      field.controller!.text = '$question，草稿应保留所选整理稿';
      field.onChanged!(field.controller!.text);
      await frames(const Duration(milliseconds: 800));
      final draft = SummaryReplyDraft.decode(await notes.draft('summary:1'));
      if (draft.parentId != parent.id ||
          draft.editId != edit.id ||
          draft.text != field.controller!.text) {
        throw StateError('Draft branch changed');
      }
      await sample('summary-follow-draft-ready-$cycle');
      final action = await wait(
        (w) => w is IconButton && w.tooltip == '发送总结追问' && w.onPressed != null,
      );
      (action.widget as IconButton).onPressed!();
      final deadline = DateTime.now().add(const Duration(seconds: 45));
      while (session.busy || session.current?.parentId != parent.id) {
        if (DateTime.now().isAfter(deadline)) {
          throw StateError('Summary request failed: ${session.error}');
        }
        await frames(const Duration(milliseconds: 100));
      }
      if (session.current!.status != 'complete' ||
          summaryReaderEdit(session.current!)?['id'] != edit.id) {
        throw StateError('Summary input not preserved');
      }
      parent = session.current!;
      children.add(parent.id);
      await sample('summary-follow-answer-ready-$cycle');
      Navigator.of(page).pop();
      await route;
      await waitForDiagnosticDisposal(
        root: Navigator.of(reader).context as Element,
        matches: (w) => w is IdeaHistoryPage,
        frames: frames,
      );
      await sample('summary-follow-page-closed-$cycle');
    }
    if (historyVisibility) {
      await runHistoryScopeProbe(
        store: store,
        root: root,
        reader: reader,
        wait: wait,
        frames: frames,
        sample: sample,
      );
    }
    final back = await wait(
      (w) => w is IconButton && w.tooltip == '返回书架' && w.onPressed != null,
    );
    (back.widget as IconButton).onPressed!();
    await wait((w) => w is InkWell && w.key == const ValueKey('shelf-open-1'));
    await sample('summary-follow-shelf-idle');
    final after = (await sha256.bind(source.openRead()).first).toString();
    if (before != after ||
        localRequests != 5 ||
        (await notes.run(original.id))!.content != original.content ||
        (await notes.byId(raw.first.id))!.body != raw.first.body) {
      throw StateError('Originals or synthetic work count changed');
    }
    final total =
        (await store
                .customSelect(
                  "SELECT count(*) n FROM idea_runs WHERE kind='summary'",
                )
                .getSingle())
            .read<int>('n');
    if (total != 1005 || (await store.usageTotals()).attempts != 5) {
      throw StateError('Missing local request records');
    }
    await File('${root.path}/summary-follow-up-probe.json').writeAsString(
      jsonEncode({
        'verified': true,
        'synthetic': true,
        'realApiRequests': 0,
        'syntheticStreamRequests': localRequests,
        'sourceBytes': await source.length(),
        'sourceSha256': after,
        'sourceUnits': 20000000,
        'rootId': original.id,
        'children': children,
        'edits': edits,
        'cycles': 4,
        'rawContextUnits': raw.fold<int>(0, (sum, n) => sum + n.body.length),
        'seededHistoryRows': 1000,
        'finalSummaryRows': total,
        'boundedHistoryRows': (await notes.runs(1)).length,
        'originalsPreserved': true,
        'draftSelectionPreserved': true,
        'callbackActionsNotPhysicalGestures': true,
        'noPdfMemoryClaim': true,
      }),
    );
  } finally {
    session.dispose();
  }
}
