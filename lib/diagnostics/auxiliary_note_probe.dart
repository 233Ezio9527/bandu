// Owned synthetic-library probe only. Never imported by the normal entry.
import 'disposal_wait.dart';

import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';

import '../core/epub_navigation.dart';
import '../core/text_filter_policy.dart';
import '../data/reader_store.dart';
import '../ui/continuous_reader.dart';
import '../ui/epub_note_page.dart';

Future<void> runAuxiliaryNoteProbe({
  required ReaderStore store,
  required Directory root,
  required Future<Element> Function(bool Function(Widget)) wait,
  required Future<void> Function(Duration) frames,
  required Future<void> Function(String) sample,
}) async {
  final plan = jsonDecode(
    await File('${root.path}/epub-note-input.json').readAsString(),
  ) as Map;
  if (plan['synthetic'] != true || plan['sourceUnits'] != 540000) {
    throw StateError('Owned auxiliary fixture required');
  }
  final source = File('${root.path}/auxiliary-fixture.epub');
  final beforeHash = (await sha256.bind(source.openRead()).first).toString();
  if (beforeHash != plan['sha256']) {
    throw StateError('Auxiliary fixture differs');
  }
  final before = await store.usageTotals();
  final sizes = <int>[];
  var pagesAfterClose = 0;
  for (var cycle = 0; cycle < 4; cycle++) {
    final reader = await wait((w) => w is ContinuousReader),
        navigator = Navigator.of(reader);
    final closed = navigator.push<void>(
      MaterialPageRoute(
        builder: (_) => EpubNotePage(
          path: source.path,
          target: const EpubTarget('OEBPS/notes.xhtml', 'note'),
          rules: const [TextFilterRule('广告')],
        ),
      ),
    );
    final page = await wait((w) => w is EpubNotePage);
    await wait((w) => w is Text && w.data == '内容较长，当前显示开头部分。');
    var longest = '';
    void text(Element element) {
      final w = element.widget;
      if (w is Text && (w.data?.length ?? 0) > longest.length) {
        longest = w.data!;
      }
      element.visitChildren(text);
    }

    text(page);
    if (longest.length < 10000 ||
        longest.length > 32768 ||
        longest.contains('广告') ||
        !longest.startsWith('银狐')) {
      throw StateError('Auxiliary preview differs or is unbounded');
    }
    sizes.add(longest.length);
    await frames(const Duration(milliseconds: 350));
    await sample('epub-note-open-$cycle');
    Navigator.of(page).pop();
    await closed;
    await frames(const Duration(milliseconds: 450));
    await wait((w) => w is ContinuousReader);
    void count(Element element) {
      if (element.widget is EpubNotePage) pagesAfterClose++;
      element.visitChildren(count);
    }

    await waitForDiagnosticDisposal(
      root: navigator.context as Element,
      matches: (w) => w is EpubNotePage,
      frames: frames,
    );
    count(navigator.context as Element);
    if (pagesAfterClose != 0) {
      throw StateError('Auxiliary page remains mounted');
    }
    await sample('epub-note-closed-$cycle');
  }
  final after = await store.usageTotals(),
      afterHash = (await sha256.bind(source.openRead()).first).toString();
  if (after.attempts != before.attempts ||
      afterHash != beforeHash ||
      sizes.toSet().length != 1) {
    throw StateError('Auxiliary probe changed sources, usage or preview');
  }
  await File('${root.path}/epub-note-probe.json').writeAsString(
    jsonEncode({
      'synthetic': true,
      'realApiRequests': 0,
      'cycles': 4,
      'sourceUnits': plan['sourceUnits'],
      'resourceBytes': plan['resourceBytes'],
      'sourceSha256': beforeHash,
      'sourcePreserved': true,
      'previewUnits': sizes,
      'maxPreviewUnits': 32768,
      'mountedPagesAfterClose': pagesAfterClose,
      'filteredLocally': true,
      'ledgerAttemptsPreserved': true,
      'canonicalRowsAdded': 0,
      'automaticGarbageCollectionRequested': false,
    }),
  );
}
