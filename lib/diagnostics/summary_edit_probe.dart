// Synthetic-library diagnostics only; normal entry never imports this file.
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';

import '../data/reader_store.dart';
import '../ideas/repository.dart';
import '../ui/idea_library.dart';
import '../ui/summary_editor.dart';
import 'disposal_wait.dart';

Future<void> runSummaryEditProbe({
  required ReaderStore store,
  required Directory root,
  required Future<Element> Function(bool Function(Widget)) wait,
  required Future<void> Function(Duration) frames,
  required Future<void> Function(String) sample,
}) async {
  final notes = IdeaRepository(store);
  final raw = (await notes.list()).first;
  final run = await notes.createRun(
    bookId: 1,
    kind: 'summary',
    question: '合成总结，不请求模型',
    snapshot: jsonEncode({
      'notes': [
        {'id': raw.id, 'body': raw.body, 'excerpt': ''},
      ],
    }),
    settings: '{}',
    model: 'local-synthetic',
  );
  await notes.output(run.id, '合成 AI 总结：银狐的线索仍需原文验证。', 'complete', '', null);
  final original = (await notes.run(run.id))!;
  final body = List.filled(300, '这些是用于检验整理历史分页的合成文字，仍然保留原始点子。').join();
  final longBody = List.filled(7, body).join();
  if (longBody.length > 64000) {
    throw StateError('Synthetic summary exceeds editing bound');
  }
  await store.transaction(() async {
    for (var batchStart = 0; batchStart < 1000; batchStart += 100) {
      await store.batch((batch) {
        for (var id = batchStart; id < batchStart + 100; id++) {
          batch.customStatement(
            'INSERT INTO idea_summary_edits(run_id,body,created) VALUES(?,?,?)',
            [run.id, id == 999 ? longBody : body, 'synthetic-$id'],
          );
        }
      });
    }
  });
  final beforeUsage = (await store.usageTotals()).attempts;
  await sample('summary-edits-seeded');
  final base = await wait((w) => w is IdeaLibraryPage);
  final savedIds = <int>[];
  for (var cycle = 0; cycle < 4; cycle++) {
    final route = Navigator.of(base).push<void>(
      MaterialPageRoute(
        builder: (_) => SummaryEditorPage(repository: notes, run: original),
      ),
    );
    final page = await wait((w) => w is SummaryEditorPage);
    final input = await wait(
      (w) =>
          w is TextField &&
          w.key == const ValueKey('summary-edit-body') &&
          w.enabled == true,
    );
    await frames(const Duration(milliseconds: 400));
    final field = input.widget as TextField;
    if (!field.controller!.text.startsWith(body)) {
      throw StateError('Latest summary body missing');
    }
    await sample('summary-editor-open-$cycle');
    field.controller!.text = '$longBody\n本轮整理 $cycle';
    Element? save;
    void findButton(Element element) {
      if (element.widget case FilledButton(child: Text(data: '保存整理版本'))) {
        save = element;
        return;
      }
      element.visitChildren(findButton);
    }

    ScrollableState? scroll;
    void findScroll(Element element) {
      if (element is StatefulElement && element.state is ScrollableState) {
        scroll = element.state as ScrollableState;
        return;
      }
      element.visitChildren(findScroll);
    }

    page.visitChildren(findScroll);
    if (scroll == null) throw StateError('Missing summary scroll');
    for (var attempt = 0; attempt < 30; attempt++) {
      findButton(page);
      if (save != null) break;
      scroll!.position.jumpTo(
        (scroll!.position.pixels + scroll!.position.viewportDimension * .6)
            .clamp(0, scroll!.position.maxScrollExtent),
      );
      await frames(const Duration(milliseconds: 100));
    }
    if (save == null) throw StateError('Missing summary save action');
    (save!.widget as FilledButton).onPressed!();
    var saved = false;
    for (var attempt = 0; attempt < 100; attempt++) {
      final latest = await store.latestSummaryEdit(run.id);
      if (latest?.body.endsWith('本轮整理 $cycle') == true) {
        savedIds.add(latest!.id);
        saved = true;
        break;
      }
      await frames(const Duration(milliseconds: 50));
    }
    if (!saved) throw StateError('Summary save did not complete');
    await wait(
      (w) =>
          w is FilledButton &&
          w.child is Text &&
          (w.child! as Text).data == '保存整理版本' &&
          w.onPressed != null,
    );
    await Navigator.of(page).maybePop();
    await route;
    await waitForDiagnosticDisposal(
      root: Navigator.of(base).context as Element,
      matches: (w) => w is SummaryEditorPage,
      frames: frames,
    );
    await sample('summary-editor-closed-$cycle');
  }
  final count =
      (await store
              .customSelect('SELECT count(*) n FROM idea_summary_edits')
              .getSingle())
          .read<int>('n');
  if (count != 1004 ||
      (await notes.run(run.id))!.content != original.content ||
      (await notes.byId(raw.id))!.body != raw.body ||
      (await store.usageTotals()).attempts != beforeUsage) {
    throw StateError('Summary editing changed original records or usage');
  }
  await File('${root.path}/summary-edits-probe.json').writeAsString(
    jsonEncode({
      'verified': true,
      'synthetic': true,
      'realApiRequests': 0,
      'runId': run.id,
      'ideaId': raw.id,
      'seededEdits': 1000,
      'finalEdits': count,
      'cycles': 4,
      'savedIds': savedIds,
      'longBodyUnits': longBody.length,
      'boundedHistoryPage': (await store.summaryEdits(run.id)).length,
      'originalPreserved': true,
      'noPdfMemoryClaim': true,
      'callbackActionsNotPhysicalGestures': true,
    }),
  );
}
