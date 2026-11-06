// Local generated-fixture diagnostics; never imported by the normal entry.
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';

import '../data/reader_store.dart';
import '../data/shelf_repository.dart';
import '../ui/continuous_reader.dart';
import '../ui/reading_preferences.dart';

Future<void> runReadingPaletteProbe({
  required ReaderStore store,
  required Directory root,
  required Future<Element> Function(bool Function(Widget)) wait,
  required Future<void> Function(Duration) frames,
  required Future<void> Function(String) sample,
}) async {
  Element? descendant(Element parent, bool Function(Widget) matches) {
    Element? result;
    void visit(Element element) {
      if (result != null) return;
      if (matches(element.widget)) {
        result = element;
        return;
      }
      element.visitChildren(visit);
    }

    parent.visitChildren(visit);
    return result;
  }

  Future<Element> preferences() async {
    final button = await wait(
      (w) => w is IconButton && w.tooltip == '阅读排版' && w.onPressed != null,
    );
    (button.widget as IconButton).onPressed!();
    final page = await wait((w) => w is ReadingPreferencesPage);
    await frames(const Duration(milliseconds: 200));
    return page;
  }

  Future<void> save(Element page) async {
    for (var n = 0; n < 3; n++) {
      final element = descendant(page, (w) => w is Scrollable);
      if (element is! StatefulElement || element.state is! ScrollableState) {
        throw StateError('No preference scroll state');
      }
      final scroll = element.state as ScrollableState;
      scroll.position.jumpTo(scroll.position.maxScrollExtent);
      await frames(const Duration(milliseconds: 200));
    }
    final button = descendant(
      page,
      (w) =>
          w is FilledButton && w.key == const ValueKey('save-reading-options'),
    );
    if (button == null || (button.widget as FilledButton).onPressed == null) {
      throw StateError('Preference save is unavailable');
    }
    (button.widget as FilledButton).onPressed!();
  }

  final before = (await store.analysisOptions(1)).revision;
  var page = await preferences();
  final positionBefore = (await store.readingState(1)).offset;
  await sample('palette-preferences-open');
  final indent = await wait(
    (w) =>
        w is DropdownButtonFormField<int> &&
        w.key == const ValueKey('reading-indent'),
  );
  (indent.widget as DropdownButtonFormField<int>).onChanged!(2);
  final palette = await wait(
    (w) =>
        w is DropdownButtonFormField<String> &&
        w.key == const ValueKey('reading-palette'),
  );
  (palette.widget as DropdownButtonFormField<String>).onChanged!('night');
  await frames(const Duration(milliseconds: 300));
  await save(page);
  await wait(
    (w) =>
        w is ContinuousReader &&
        w.options.background == 0xff181c20 &&
        w.options.firstLineIndent == 2,
  );
  await sample('palette-night-reader');
  final night = await ShelfRepository(store, root).reading(1);
  final positionAfter = (await store.readingState(1)).offset;
  page = await preferences();
  final resetIndent = await wait(
    (w) =>
        w is DropdownButtonFormField<int> &&
        w.key == const ValueKey('reading-indent'),
  );
  (resetIndent.widget as DropdownButtonFormField<int>).onChanged!(-1);
  final resetPalette = await wait(
    (w) =>
        w is DropdownButtonFormField<String> &&
        w.key == const ValueKey('reading-palette'),
  );
  (resetPalette.widget as DropdownButtonFormField<String>).onChanged!(
    'original',
  );
  await frames(const Duration(milliseconds: 300));
  await save(page);
  await wait(
    (w) =>
        w is ContinuousReader &&
        w.options.background == null &&
        w.options.firstLineIndent == -1,
  );
  await sample('palette-restored-reader');
  final restored = await ShelfRepository(store, root).reading(1);
  final after = (await store.analysisOptions(1)).revision;
  if (before != after ||
      restored.foreground != null ||
      restored.background != null ||
      (positionBefore - positionAfter).abs() > 120) {
    throw StateError('Palette probe changed source or lost its anchor');
  }
  await File('${root.path}/palette-probe.json').writeAsString(
    jsonEncode({
      'synthetic': true,
      'realApiRequests': 0,
      'analysisRevisionBefore': before,
      'analysisRevisionAfter': after,
      'night': night.toJson(),
      'restored': restored.toJson(),
      'sourcePositionBefore': positionBefore,
      'sourcePositionAfter': positionAfter,
      'maxAnchorDriftUnits': 120,
      'perBook': 1,
    }),
  );
}
