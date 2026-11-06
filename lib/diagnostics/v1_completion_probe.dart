// Diagnostic-only callbacks on an explicitly owned synthetic library.
// Normal packages build main.dart and never import this entry's probes.
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';

import '../data/import_review.dart';
import '../data/reader_store.dart';
import '../data/shelf_repository.dart';
import '../ui/continuous_reader.dart';
import '../ui/cover_crop_dialog.dart';
import '../ui/cover_image.dart';
import '../ui/import_review_dialog.dart';
import '../ui/reader_workspace.dart';
import '../ui/reading_preferences.dart';

List<Element> _elements() {
  final result = <Element>[];
  void visit(Element element) {
    result.add(element);
    element.visitChildren(visit);
  }

  final root = WidgetsBinding.instance.rootElement;
  if (root != null) visit(root);
  return result;
}

Element? _descendant(Element parent, bool Function(Widget) matches) {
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

Future<void> _absent(
  bool Function(Widget) matches,
  Future<void> Function(Duration) frames,
) async {
  final watch = Stopwatch()..start();
  while (_elements().any((element) => matches(element.widget))) {
    if (watch.elapsed >= const Duration(seconds: 10)) {
      throw StateError('V1 diagnostic modal did not dispose');
    }
    await frames(const Duration(milliseconds: 80));
  }
}

Future<void> runV1CompletionProbeCycle({
  required ReaderStore store,
  required Directory root,
  required int cycle,
  required int cycles,
  required Future<Element> Function(bool Function(Widget)) wait,
  required Future<void> Function(Duration) frames,
  required Future<void> Function(String) sample,
}) async {
  final resolved = await root.resolveSymbolicLinks();
  if (!RegExp(
        r'^D:[\\/]codex-toolchains[\\/]benchmarks[\\/]bandu-full-v058-[^\\/]+$',
        caseSensitive: false,
      ).hasMatch(resolved) ||
      cycle < 0 ||
      cycle >= cycles) {
    throw StateError('Owned V1 completion benchmark and valid cycle required');
  }
  final input = jsonDecode(
    await File('${root.path}/v1-ui-input.json').readAsString(),
  ) as Map<String, dynamic>;
  if (input['synthetic'] != true ||
      input['realRequests'] != 0 ||
      input['cycles'] != cycles) {
    throw StateError('Explicit V1 generated-fixture manifest required');
  }
  final shelf = ShelfRepository(store, root);
  final beforeExperience = await shelf.experience(1);
  final beforeReading = await shelf.reading(1);
  if (!beforeExperience.panelExpanded ||
      beforeExperience.toolbarCollapsed ||
      beforeExperience.chromeHidden ||
      beforeExperience.autoEnabled ||
      beforeReading.background != null ||
      beforeReading.foreground != null) {
    throw StateError(
      'V1 probe expects the prepared paused/original reader defaults',
    );
  }
  final initialReader = await wait((widget) => widget is ContinuousReader);
  if (initialReader is! StatefulElement) {
    throw StateError('Expected a stateful production reader');
  }
  final readerState = initialReader.state;
  final positionBefore = (await store.readingState(1)).offset;
  Future<Map<String, Object?>> metadata() async {
    final counts = await store.customSelect('''SELECT
      (SELECT COUNT(*) FROM books) AS books,
      (SELECT COUNT(*) FROM ai_explanations) AS explanations,
      (SELECT SUM(length(content)) FROM ai_explanations) AS history_characters,
      (SELECT COUNT(*) FROM ai_usage_attempts) AS usage_rows,
      (SELECT COUNT(*) FROM quotes) AS quotes,
      (SELECT COUNT(*) FROM ideas) AS ideas''').getSingle();
    return Map<String, Object?>.of(counts.data);
  }

  final beforeMetadata = await metadata();
  final usageBefore = await store.usageTotals();
  final report = <String, Object?>{
    'verified': false,
    'synthetic': true,
    'cycle': cycle,
    'cycles': cycles,
    'sourceBookId': 1,
    'sourcePositionBefore': positionBefore,
    'metadataBefore': beforeMetadata,
    'steps': <Map<String, Object?>>[],
    'forcedGc': false,
    'globalImageCacheCleared': false,
    'inputMethod': 'Production widget callbacks; no physical input or foreground FPS claim.',
    'historyScope': 'AI history counts/character totals and personal-record counts; final independent audit must verify original and historical body hashes.',
  };
  final steps = report['steps']! as List<Map<String, Object?>>;
  Future<void> preserveReader(String name) async {
    final current = await wait((widget) => widget is ContinuousReader);
    if (current is! StatefulElement || !identical(current.state, readerState)) {
      throw StateError('V1 $name remounted the production reader');
    }
    await sample('v1-$cycle-$name');
    final saved = await store.readingState(1);
    final experience = await shelf.experience(1);
    steps.add({
      'name': name,
      'utcMs': DateTime.now().toUtc().millisecondsSinceEpoch,
      'readerStateRetained': true,
      'savedOffset': saved.offset,
      'experience': experience.toJson(),
      'rssMiB': ProcessInfo.currentRss / 1048576,
      'imageCacheBytes': PaintingBinding.instance.imageCache.currentSizeBytes,
      'imageCacheLiveImages':
          PaintingBinding.instance.imageCache.liveImageCount,
    });
  }

  Future<void> press(Key key) async {
    final element = await wait(
      (widget) =>
          widget.key == key &&
          (widget is IconButton && widget.onPressed != null ||
              widget is ButtonStyleButton && widget.onPressed != null),
    );
    switch (element.widget) {
      case IconButton widget:
        widget.onPressed!();
      case ButtonStyleButton widget:
        widget.onPressed!();
    }
    await frames(const Duration(milliseconds: 400));
  }

  Future<void> expectWorkspace(bool Function(ReaderWorkspace) predicate) async {
    await wait((widget) => widget is ReaderWorkspace && predicate(widget));
  }

  Future<void> palette(String value) async {
    final button = await wait(
      (widget) =>
          widget is IconButton &&
          widget.tooltip == '阅读排版' &&
          widget.onPressed != null,
    );
    (button.widget as IconButton).onPressed!();
    final page = await wait((widget) => widget is ReadingPreferencesPage);
    final select = await wait(
      (widget) =>
          widget is DropdownButtonFormField<String> &&
          widget.key == const ValueKey('reading-palette'),
    );
    (select.widget as DropdownButtonFormField<String>).onChanged!(value);
    await frames(const Duration(milliseconds: 200));
    // Lazy preference controls must be built before invoking their real save.
    for (var attempt = 0; attempt < 3; attempt++) {
      final element = _descendant(page, (widget) => widget is Scrollable);
      if (element is! StatefulElement || element.state is! ScrollableState) {
        throw StateError('V1 reading preferences have no scroll state');
      }
      final scroll = element.state as ScrollableState;
      scroll.position.jumpTo(scroll.position.maxScrollExtent);
      await frames(const Duration(milliseconds: 150));
    }
    await press(const ValueKey('save-reading-options'));
    await _absent((widget) => widget is ReadingPreferencesPage, frames);
    await wait(
      (widget) =>
          widget is ContinuousReader &&
          (value == 'night'
              ? widget.options.background == 0xff181c20
              : widget.options.background == null),
    );
  }

  Future<File> fixture(String kind) async {
    final entry = input[kind] as Map<String, dynamic>;
    final filename = entry['file'] as String;
    if (filename != (kind == 'pdf' ? 'preview.pdf' : 'cover.png')) {
      throw StateError('Unexpected V1 fixture filename');
    }
    final file = File('${root.path}/v1-ui-input/$filename');
    final path = await file.resolveSymbolicLinks();
    final prefix =
        '$resolved${Platform.pathSeparator}v1-ui-input${Platform.pathSeparator}';
    if (!path.startsWith(prefix) ||
        await file.length() != entry['bytes'] ||
        (await sha256.bind(file.openRead()).first).toString() !=
            entry['sha256']) {
      throw StateError(
        'V1 generated fixture changed or escaped its owned root',
      );
    }
    return file;
  }

  try {
    await press(const ValueKey('collapse-companion-panel'));
    await expectWorkspace((workspace) => !workspace.value.panelExpanded);
    await preserveReader('panel-collapsed');
    await press(const ValueKey('expand-companion-panel'));
    await expectWorkspace((workspace) => workspace.value.panelExpanded);
    await preserveReader('panel-expanded');
    await press(const ValueKey('collapse-reader-toolbar'));
    await expectWorkspace((workspace) => workspace.value.toolbarCollapsed);
    await preserveReader('toolbar-collapsed');
    await press(const ValueKey('expand-reader-toolbar'));
    await expectWorkspace((workspace) => !workspace.value.toolbarCollapsed);
    await preserveReader('toolbar-expanded');
    await press(const ValueKey('toggle-reading-chrome'));
    await expectWorkspace((workspace) => workspace.value.chromeHidden);
    await preserveReader('chrome-hidden');
    await press(const ValueKey('toggle-reading-chrome'));
    await expectWorkspace((workspace) => !workspace.value.chromeHidden);
    await preserveReader('chrome-restored');
    if (cycle == 0 || cycle == cycles - 1) {
      final panelBefore =
          (await wait(
                (widget) =>
                    widget is Material &&
                    widget.key == const ValueKey('reader-companion-panel'),
              )).widget
              as Material;
      await palette('night');
      await preserveReader('night-theme');
      final panel =
          (await wait(
                (widget) =>
                    widget is Material &&
                    widget.key == const ValueKey('reader-companion-panel'),
              )).widget
              as Material;
      final expectedPanel = Color.lerp(
        const Color(0xff181c20),
        const Color(0xffdfe4e0),
        .05,
      );
      final night = await shelf.reading(1);
      if (night.background != 0xff181c20 ||
          night.foreground != 0xffdfe4e0 ||
          panel.color != expectedPanel ||
          panel.color == panelBefore.color) {
        throw StateError('V1 theme did not link reader and companion panel');
      }
      report['nightPanelArgb'] = panel.color!.toARGB32();
      await palette('original');
      await preserveReader('original-theme-restored');
      final base = await wait((widget) => widget is ContinuousReader);
      final previewFuture = showImportReview(
        base,
        await fixture('pdf'),
        'v1-preview.pdf',
        const ImportReviewSettings(),
      );
      final dialog = await wait((widget) => widget is ImportReviewDialog);
      await wait(
        (widget) =>
            widget is FilledButton &&
            widget.key == const ValueKey('import-review-confirm') &&
            widget.onPressed != null,
      );
      final previewImage = _descendant(
        dialog,
        (widget) => widget is Image && widget.image is MemoryImage,
      );
      final previewText = _descendant(
        dialog,
        (widget) =>
            widget is SelectableText &&
            widget.key == const ValueKey('import-body-preview'),
      );
      if (previewImage == null ||
          previewText == null ||
          !((previewText.widget as SelectableText).data ?? '').contains(
            'Synthetic V1 preview fixture.',
          )) {
        throw StateError('V1 native PDF preview lacks its bounded image/text');
      }
      await sample('v1-$cycle-native-preview-ready');
      final cancel = _descendant(
        dialog,
        (widget) =>
            widget is TextButton &&
            widget.child is Text &&
            (widget.child as Text).data == '跳过此文件',
      );
      if (cancel == null) {
        throw StateError('V1 import cancellation is unavailable');
      }
      (cancel.widget as TextButton).onPressed!();
      if (await previewFuture != null) {
        throw StateError('V1 diagnostic import unexpectedly accepted');
      }
      await _absent((widget) => widget is ImportReviewDialog, frames);
      await preserveReader('native-preview-cancelled');
      report['nativePdfPreviewCancelled'] = true;
      report['nativePdfPreviewPublishedBook'] = false;

      final cover = await fixture('cover');
      final preview = await decodeCoverPreview(await cover.readAsBytes());
      try {
        final context = await wait((widget) => widget is ContinuousReader);
        final future = showCoverCropDialog(context, preview);
        await wait((widget) => widget is CoverCropDialog);
        final zoom = await wait(
          (widget) =>
              widget is Slider &&
              widget.key == const ValueKey('cover-crop-zoom'),
        );
        (zoom.widget as Slider).onChanged!(1.5);
        await frames(const Duration(milliseconds: 200));
        await sample('v1-$cycle-cover-crop-ready');
        await press(const ValueKey('cover-crop-confirm'));
        final crop = await future;
        if (crop == null ||
            !crop.isFinite ||
            crop.isEmpty ||
            crop.left < 0 ||
            crop.top < 0 ||
            crop.right > 1 ||
            crop.bottom > 1 ||
            (crop.width * preview.width / (crop.height * preview.height) -
                        2 / 3)
                    .abs() >
                .000001) {
          throw StateError(
            'V1 cover crop returned invalid canonical coordinates',
          );
        }
        report['coverCrop'] = {
          'previewWidth': preview.width,
          'previewHeight': preview.height,
          'normalizedRect': [crop.left, crop.top, crop.width, crop.height],
          'zoom': 1.5,
          'confirmed': true,
          'savedAsBookCover': false,
        };
        await _absent((widget) => widget is CoverCropDialog, frames);
      } finally {
        preview.dispose();
        report['coverPreviewImageDisposeCalled'] = true;
      }
      await preserveReader('cover-crop-closed');
    }
    final afterExperience = await shelf.experience(1);
    final afterReading = await shelf.reading(1);
    final afterMetadata = await metadata();
    final usageAfter = await store.usageTotals();
    final positionAfter = (await store.readingState(1)).offset;
    report.addAll({
      'sourcePositionAfter': positionAfter,
      'sourcePositionDelta': positionAfter - positionBefore,
      'metadataAfter': afterMetadata,
      'newUsageAttempts': usageAfter.attempts - usageBefore.attempts,
      'mountedImportReviewDialogsAfter': _elements()
          .where((element) => element.widget is ImportReviewDialog)
          .length,
      'mountedCoverCropDialogsAfter': _elements()
          .where((element) => element.widget is CoverCropDialog)
          .length,
    });
    if (jsonEncode(beforeExperience.toJson()) !=
            jsonEncode(afterExperience.toJson()) ||
        jsonEncode(beforeReading.toJson()) !=
            jsonEncode(afterReading.toJson()) ||
        jsonEncode(beforeMetadata) != jsonEncode(afterMetadata) ||
        usageBefore.attempts != usageAfter.attempts ||
        usageBefore.reportedTokens != usageAfter.reportedTokens ||
        positionBefore != positionAfter) {
      throw StateError(
        'V1 UI cycle changed its canonical offset, settings, history or ledger',
      );
    }
    report['verified'] = true;
  } catch (error) {
    report['error'] = '$error';
    rethrow;
  } finally {
    await File('${root.path}/v1-ui-cycle-$cycle.json')
        .writeAsString(const JsonEncoder.withIndent('  ').convert(report));
  }
}
