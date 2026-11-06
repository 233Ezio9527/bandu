// Generated-library diagnostics only; normal entry never imports this file.
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';

import '../data/reader_store.dart';
import '../ideas/repository.dart';
import '../ui/idea_editor.dart';
import '../ui/idea_library.dart';
import 'summary_edit_probe.dart';

Future<void> runIdeaManagementProbe({
  required ReaderStore store,
  required Directory root,
  required Future<Element> Function(bool Function(Widget)) wait,
  required Future<void> Function(Duration) frames,
  required Future<void> Function(String) sample,
}) async {
  final repository = IdeaRepository(store), clock = Stopwatch()..start();
  const count = 10000, edits = 20;
  final body = List.filled(320, '银狐的线索仍需原文验证，这只是读者自己的想法。').join();
  if (body.length > 8000) {
    throw StateError('Synthetic idea exceeds input bound');
  }
  final now = DateTime.now().toIso8601String();
  if ((await store.customSelect('SELECT COUNT(*) n FROM ideas').getSingle())
          .read<int>('n') !=
      0) {
    throw StateError('Expected fresh generated library');
  }
  await store.transaction(() async {
    for (var offset = 0; offset < count; offset += 128) {
      await store.batch((batch) {
        for (var n = offset; n < (offset + 128).clamp(0, count); n++) {
          batch.customStatement(
            'INSERT INTO ideas(id,book_id,body,tags,created,explanation_id,excerpt,title) VALUES(?,1,?,\'[]\',?,NULL,\'\',?)',
            [n + 1, body, now, '生成点子 ${n + 1}'],
          );
          batch.customStatement(
            'INSERT INTO idea_revisions(idea_id,title,body,tags,created) VALUES(?,?,?,\'[]\',?)',
            [n + 1, '较早的生成点子 ${n + 1}', body, now],
          );
        }
      });
    }
  });
  final seedMs = clock.elapsedMilliseconds;
  await sample('ideas-seeded');
  final entry = await wait((w) => w is IconButton && w.tooltip == '跨书灵感总览');
  (entry.widget as IconButton).onPressed!();
  await wait((w) => w is IdeaLibraryPage);
  await wait((w) => w is PopupMenuButton<String> && w.tooltip == '管理点子');
  await sample('ideas-library-open');
  final selected = (await repository.list()).first;
  for (var cycle = 0; cycle < edits; cycle++) {
    final menu = await wait(
      (w) => w is PopupMenuButton<String> && w.tooltip == '管理点子',
    );
    (menu.widget as PopupMenuButton<String>).onSelected!('edit');
    await wait((w) => w is IdeaEditorPage);
    await frames(const Duration(milliseconds: 300));
    final input = await wait(
      (w) => w is TextField && w.key == const ValueKey('edit-idea-title'),
    );
    (input.widget as TextField).controller!.text = '循环编辑 $cycle';
    await sample('idea-editor-open-$cycle');
    // This diagnostic invokes the actual save action; native integration covers
    // pointer scrolling and taps separately.
    Element? save;
    void visit(Element element) {
      if (element.widget case FilledButton(child: Text(data: '保存修改'))) {
        save = element;
        return;
      }
      element.visitChildren(visit);
    }

    final page = await wait((w) => w is IdeaEditorPage);
    // The lazy editor may not have built the save button yet.
    Element? scroll;
    void findScroll(Element element) {
      if (element is StatefulElement && element.state is ScrollableState) {
        scroll = element;
        return;
      }
      element.visitChildren(findScroll);
    }

    page.visitChildren(findScroll);
    if (scroll is! StatefulElement) throw StateError('Missing editor scroll');
    final state = (scroll as StatefulElement).state as ScrollableState;
    for (var attempt = 0; attempt < 20; attempt++) {
      visit(page);
      if (save != null) break;
      state.position.jumpTo(
        (state.position.pixels + state.position.viewportDimension * .7).clamp(
          0,
          state.position.maxScrollExtent,
        ),
      );
      await frames(const Duration(milliseconds: 150));
    }
    visit(page);
    if (save == null) throw StateError('Editor save action is missing');
    (save!.widget as FilledButton).onPressed!();
    await wait((w) => w is IdeaLibraryPage);
    for (var attempt = 0; attempt < 100; attempt++) {
      if ((await repository.byId(selected.id))!.title == '循环编辑 $cycle') break;
      await frames(const Duration(milliseconds: 50));
    }
    await frames(const Duration(milliseconds: 350));
    await sample('idea-editor-closed-$cycle');
  }
  final revisions =
      (await store
              .customSelect('SELECT COUNT(*) n FROM idea_revisions')
              .getSingle())
          .read<int>('n');
  if (revisions != count + edits ||
      (await repository.revisions(selected.id)).length != 20 ||
      (await repository.byId(selected.id))!.title != '循环编辑 19') {
    throw StateError('Idea revisions were lost');
  }
  await runSummaryEditProbe(
    store: store,
    root: root,
    wait: wait,
    frames: frames,
    sample: sample,
  );
  final page = await wait((w) => w is IdeaLibraryPage);
  Navigator.pop(page);
  await frames(const Duration(milliseconds: 400));
  await sample('ideas-reader-return');
  await File('${root.path}/ideas-probe.json').writeAsString(
    jsonEncode({
      'synthetic': true,
      'realApiRequests': 0,
      'seededIdeas': count,
      'seededRevisions': count,
      'editedVersions': edits,
      'finalRevisions': revisions,
      'bodyUnits': body.length,
      'selectedIdea': selected.id,
      'boundedListPage': (await repository.list()).length,
      'boundedRevisionPage': (await repository.revisions(selected.id)).length,
      'seedMs': seedMs,
      'callbackActionsNotPhysicalGestures': true,
    }),
  );
}
