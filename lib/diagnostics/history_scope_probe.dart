// Owned synthetic complete-app probe only; not imported by the normal entry.
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';

import '../ai/key_vault.dart';
import '../ai/repository.dart';
import '../data/reader_store.dart';
import '../ideas/repository.dart';
import '../ideas/session.dart';
import '../ui/ai_markdown.dart';
import '../ui/idea_library.dart';
import 'disposal_wait.dart';

class _NoHistoryCredentials implements KeyVault {
  int reads = 0;
  @override
  Future<String?> read(String id) async {
    reads++;
    throw StateError('A history view must not read credentials');
  }

  @override
  Future<void> write(String id, String value) async =>
      throw StateError('Not used');
  @override
  Future<void> delete(String id) async => throw StateError('Not used');
}

Future<void> runHistoryScopeProbe({
  required ReaderStore store,
  required Directory root,
  required Element reader,
  required Future<Element> Function(bool Function(Widget)) wait,
  required Future<void> Function(Duration) frames,
  required Future<void> Function(String) sample,
}) async {
  final notes = IdeaRepository(store), ai = AiRepository(store);
  final settings = await ai.settings(1), profile = (await ai.profiles()).single;
  final origin = await ai.create(
    await store.selection(1, 0, 20),
    profile,
    settings,
  );
  const excerpt = '合成旧解释引用，不是当前原文证据。';
  const answer = '合成旧历史回答，需要读者主动选择查看。';
  await ai.save(origin.update(content: excerpt, status: 'complete'));
  final note = await notes.add(
    1,
    '读者自己的合成猜想。',
    [],
    explanationId: origin.id,
    excerpt: excerpt,
  );
  final old = await notes.createRun(
    bookId: 1,
    ideaId: note.id,
    kind: 'discussion',
    question: '合成旧讨论，未调用模型',
    snapshot: jsonEncode({
      'filterVersion': (await store.filterPolicy(1)).version,
      'ids': [note.id],
      'notes': [note.snapshot()],
      'context': [],
      'omitted': false,
    }),
    settings: jsonEncode(settings.toJson()),
    model: 'local-synthetic',
  );
  await notes.output(old.id, answer, 'complete', '', null);
  final original = (await notes.run(old.id))!;
  var revision = 0, generationAttempts = 0;
  final vault = _NoHistoryCredentials();
  final session = IdeaSession(
    notes,
    ai,
    vault,
    checkSource: (_, _) async => throw StateError(
      'Synthetic older source is outside the selected range',
    ),
    scopeRevision: () => revision,
    available: () => true,
    requestFactory: () {
      generationAttempts++;
      throw StateError('No generation in history probe');
    },
  );
  List<Element> elements() {
    final result = <Element>[];
    void visit(Element e) {
      result.add(e);
      e.visitChildren(visit);
    }

    final element = WidgetsBinding.instance.rootElement;
    if (element != null) visit(element);
    return result;
  }

  bool visible() => elements().any(
    (e) =>
        e.widget is AiMarkdown &&
        (e.widget as AiMarkdown).data.contains(answer),
  );
  final usage = (await store.usageTotals()).attempts;
  final ranges =
      (await store
              .customSelect(
                'SELECT start,end FROM read_ranges WHERE book_id=1 ORDER BY start',
              )
              .get())
          .map((r) => r.data)
          .toList();
  final position = (await store.readingState(1)).offset;
  try {
    final route = Navigator.of(reader).push<void>(
      MaterialPageRoute(
        builder: (_) => IdeaHistoryPage(
          repository: notes,
          session: session,
          bookId: 1,
          idea: note,
        ),
      ),
    );
    final page = await wait((w) => w is IdeaHistoryPage);
    final reveal = await wait(
      (w) =>
          w is TextButton &&
          w.key == ValueKey('reveal-history-${old.id}') &&
          w.onPressed != null,
    );
    await sample('history-scope-folded');
    if (visible()) {
      throw StateError('Protected history was automatically visible');
    }
    (reveal.widget as TextButton).onPressed!();
    final confirm = await wait(
      (w) =>
          w is FilledButton &&
          w.child is Text &&
          (w.child as Text).data == '仍然查看' &&
          w.onPressed != null,
    );
    await sample('history-scope-warning');
    (confirm.widget as FilledButton).onPressed!();
    await wait((w) => w is AiMarkdown && w.data.contains(answer));
    await sample('history-scope-revealed');
    final send = await wait((w) => w is IconButton && w.tooltip == '发送点子追问');
    if ((send.widget as IconButton).onPressed != null) {
      throw StateError('Revealing history enabled prohibited reuse');
    }
    revision++;
    if (page is! StatefulElement || page.state is! WidgetsBindingObserver) {
      throw StateError('Missing history observer');
    }
    (page.state as WidgetsBindingObserver).didChangeAppLifecycleState(
      AppLifecycleState.resumed,
    );
    final deadline = DateTime.now().add(const Duration(seconds: 45));
    while (visible()) {
      if (DateTime.now().isAfter(deadline)) {
        throw StateError('History reveal was not revoked');
      }
      await frames(const Duration(milliseconds: 100));
    }
    await sample('history-scope-refolded');
    // Compare while the history route is current. Once the reader is shown
    // again, its normal two-second read admission is legitimate independent work.
    final rangesAfterView =
        (await store
                .customSelect(
                  'SELECT start,end FROM read_ranges WHERE book_id=1 ORDER BY start',
                )
                .get())
            .map((r) => r.data)
            .toList();
    final positionAfterView = (await store.readingState(1)).offset;
    if (jsonEncode(rangesAfterView) != jsonEncode(ranges) ||
        positionAfterView != position) {
      throw StateError('Viewing history widened the stored reading range');
    }
    Navigator.of(page).pop();
    await route;
    await waitForDiagnosticDisposal(
      root: Navigator.of(reader).context as Element,
      matches: (w) => w is IdeaHistoryPage,
      frames: frames,
    );
    await sample('history-scope-closed');
    if ((await store.usageTotals()).attempts != usage ||
        vault.reads != 0 ||
        generationAttempts != 0 ||
        (await notes.run(old.id))!.snapshot != original.snapshot ||
        (await notes.run(old.id))!.content != answer) {
      throw StateError(
        'History viewing changed source, paid work, read ranges or saved records',
      );
    }
    await File('${root.path}/history-scope-probe.json').writeAsString(
      jsonEncode({
        'verified': true,
        'synthetic': true,
        'realApiRequests': 0,
        'generationAttempts': generationAttempts,
        'vaultReads': vault.reads,
        'originId': origin.id,
        'ideaId': note.id,
        'runId': old.id,
        'sourceStart': 0,
        'sourceEnd': 20,
        'rangesBeforeAndAfter': ranges,
        'positionBeforeAndAfter': position,
        'readCheckBeforeReturningToReader': true,
        'usageAttemptsBeforeAndAfter': usage,
        'defaultFolded': true,
        'explicitReveal': true,
        'reuseStillBlocked': true,
        'scopeRevisionRevokedReveal': true,
        'originalRecordsPreserved': true,
        'controlledDenyCallback': true,
        'callbackActionsNotPhysicalGestures': true,
      }),
    );
  } finally {
    session.dispose();
  }
}
