// Synthetic diagnostic only; lib/main.dart never imports this module.
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';

import '../data/chapter_visibility.dart';
import '../data/reader_store.dart';
import '../ui/chapter_editor_page.dart';

Future<void> runChapterEditorProbe({
  required ReaderStore store,
  required Directory root,
  required Future<Element> Function(bool Function(Widget)) wait,
  required Future<void> Function(Duration) frames,
  required Future<void> Function(String) sample,
}) async {
  final before = (await store.analysisOptions(1)).revision;
  final entries = await store.chapters(1);
  final stopwatch = Stopwatch()..start();
  final titles = await visibleChapterTitles(store, 1, entries, ceiling: 3000);
  stopwatch.stop();
  final menu = await wait(
    (w) => w is PopupMenuButton<String> && w.tooltip == '更多',
  );
  (menu.widget as PopupMenuButton<String>).onSelected!('chapterEdit');
  final page = await wait((w) => w is ChapterEditorPage);
  final edit = await wait(
    (w) => w is PopupMenuButton<String> && w.tooltip == '编辑第 1 节' && w.enabled,
  );
  await sample('chapter-editor-open');
  (edit.widget as PopupMenuButton<String>).onSelected!('rename');
  final dialog = await wait(
    (w) =>
        w is AlertDialog &&
        w.title is Text &&
        (w.title as Text).data == '修改章节标题',
  );
  await sample('chapter-title-dialog-open');
  Navigator.of(dialog).pop();
  await frames(const Duration(milliseconds: 500));
  Navigator.of(page).pop();
  await frames(const Duration(milliseconds: 500));
  await sample('chapter-editor-reader-return');
  final after = (await store.analysisOptions(1)).revision;
  if (before != after ||
      entries.isEmpty ||
      titles.isEmpty ||
      titles.length >= entries.length) {
    throw StateError(
      'Chapter editor probe changed source dependencies or visibility is invalid',
    );
  }
  await File('${root.path}/chapter-editor-probe.json').writeAsString(
    jsonEncode({
      'synthetic': true,
      'realApiRequests': 0,
      'edited': false,
      'analysisRevisionBefore': before,
      'analysisRevisionAfter': after,
      'queriedChapters': entries.length,
      'visibleTitleStarts': titles.toList()..sort(),
      'titleQueryMsExcludingSamples': stopwatch.elapsedMilliseconds,
      'titleCeiling': 3000,
      'readScopeSource': 'explicit synthetic first 3000 units',
    }),
  );
}
