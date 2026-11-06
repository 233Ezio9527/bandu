import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/data/book_import.dart';
import 'package:bandu_reader/data/pdf_options.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/shelf_repository.dart';
import 'package:bandu_reader/main.dart';
import 'package:bandu_reader/ui/pdf_surface.dart';
import 'package:bandu_reader/ui/reading_marks_page.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'analysis_reader_test.dart' show screenshot, until;

const nativeV058PdfNavigationScreenshots = [
  '01-pdf-source-highlight.png',
  '02-pdf-highlight-expired-saved-mark.png',
  '03-pdf-returned-original-viewport.png',
];

/// Actual Windows PDFium/viewer/Main UI, sharing the completion target's native
/// binding. Its warm-up test frames are never ordinary performance evidence.
Future<void> nativePdfNavigationScenario(WidgetTester tester) async {
  const output = String.fromEnvironment('BANDU_TEST_OUTPUT');
  if (output.isEmpty) throw StateError('Owned058 native output is required');
  final parent = await Directory(output).create(recursive: true);
  final root = await parent.createTemp('v1-completion-v058-pdf-navigation-');
  final canonical = await root.resolveSymbolicLinks();
  if (!p.equals(p.normalize(root.absolute.path), p.normalize(canonical)) ||
      !RegExp(
        r'^[CD]:[\\/]codex-toolchains[\\/](?:builds|authoring)[\\/]bandu-build-v058[^\\/]*[\\/]artifacts[\\/]integration[\\/]v1-completion-v058-pdf-navigation-[A-Za-z0-9_-]+$',
        caseSensitive: false,
      ).hasMatch(canonical)) {
    throw StateError('PDF navigation must use its owned058 native tree');
  }
  final sourceRoot = parent.parent.parent.path;
  final fixtures = await Directory(p.join(root.path, 'fixtures')).create();
  await Directory(p.join(root.path, 'screenshots')).create();
  final fixture = await File(
    p.join(sourceRoot, 'test', 'fixtures', 'pdf', 'mixed.pdf'),
  ).copy(p.join(fixtures.path, 'source.pdf'));
  final hash = '${await sha256.bind(fixture.openRead()).first}';
  expect(
    hash,
    '1e046d3a34f1d208c2ce76e1c1f394e604aee9a8c2f411ddb624dd5bf69f0cfe',
  );
  final store = ReaderStore(File(p.join(root.path, 'reader.sqlite')));
  final originals = Directory(p.join(root.path, 'originals'));
  final shelf = ShelfRepository(store, root), capture = GlobalKey();
  final shots = <String>[];
  var factories = 0;
  PdfSurfaceState surface() =>
      tester.state<PdfSurfaceState>(find.byType(PdfSurface));
  Future<T> drive<T>(Future<T> operation) async {
    var done = false;
    T? value;
    Object? failure;
    operation.then(
      (result) {
        value = result;
        done = true;
      },
      onError: (Object error, StackTrace _) {
        failure = error;
        done = true;
      },
    );
    await until(tester, () async => done);
    if (failure != null) throw failure!;
    return value as T;
  }

  Future<void> tap(Finder finder) async {
    await until(tester, () async {
      if (finder.evaluate().isEmpty) return false;
      await Scrollable.ensureVisible(tester.element(finder), alignment: .5);
      await tester.pump(const Duration(milliseconds: 100));
      return finder.hitTestable().evaluate().length == 1;
    });
    expect(finder.hitTestable(), findsOneWidget);
    await tester.tap(finder);
    await tester.pump();
  }

  Future<void> sourceJump() async {
    await tap(find.byTooltip('更多'));
    await until(
      tester,
      () async => find.text('书签、划线与笔记').evaluate().isNotEmpty,
    );
    await tap(find.text('书签、划线与笔记'));
    await until(
      tester,
      () async =>
          find.byType(ReadingMarksPage).evaluate().isNotEmpty &&
          find.text('回到原文').evaluate().isNotEmpty,
    );
    await tap(find.text('回到原文'));
    await until(
      tester,
      () async =>
          find.byType(ReadingMarksPage).evaluate().isEmpty &&
          find.byType(PdfSurface).evaluate().isNotEmpty &&
          surface().currentPosition?.page == 0 &&
          tester
                  .widget<PdfSurface>(find.byType(PdfSurface))
                  .navigationHighlight !=
              null &&
          surface().paintedNavigationHighlightRectCount > 0,
    );
  }

  Future<void> shot(String name) async {
    await tester.pump(const Duration(milliseconds: 50));
    await screenshot(capture, p.join(root.path, 'screenshots', name));
    shots.add(name);
  }

  void samePosition(PdfPosition actual, PdfPosition expected) {
    expect(actual.page, expected.page);
    expect(actual.fraction, closeTo(expected.fraction, .02));
    expect(actual.xFraction, closeTo(expected.xFraction, .02));
    expect(actual.zoomRatio, closeTo(expected.zoomRatio!, .005));
  }

  tester.testTextInput.register();
  try {
    final imported = await BookImportJob(
      store,
      originals,
    ).run('PDF 来源返回.pdf', fixture.openRead());
    expect(imported.status, BookImportStatus.imported, reason: imported.error);
    final book = imported.bookId!;
    await AiRepository(
      store,
    ).saveSettings(book, const CompanionSettings(strict: false, recall: false));
    await shelf.savePdfReading(
      book,
      const PdfReadingOptions(mode: 'scroll', fit: 'width'),
    );
    await tester.pumpWidget(
      RepaintBoundary(
        key: capture,
        child: BanduApp(
          store: store,
          library: originals,
          container: root,
          requestFactory: () {
            factories++;
            throw StateError('No network in PDF navigation');
          },
        ),
      ),
    );
    final open = find.byKey(ValueKey('shelf-open-$book'));
    await until(tester, () async => open.evaluate().isNotEmpty);
    await tap(open);
    await until(
      tester,
      () async =>
          find.byType(PdfSurface).evaluate().isNotEmpty &&
          surface().controller.isReady &&
          (await store.pdfIndexState(book))?.complete == true,
    );
    final first = (await store.pdfPage(book, 0))!;
    final source = await store.selection(book, first.start, first.start + 20);
    await store.saveQuote(source);
    // Reopening loads the saved-mark revision through the real app path.
    await tap(find.byTooltip('返回书架'));
    await until(
      tester,
      () async =>
          open.evaluate().isNotEmpty &&
          find.byType(PdfSurface).evaluate().isEmpty,
    );
    await tap(open);
    await until(
      tester,
      () async =>
          find.byType(PdfSurface).evaluate().isNotEmpty &&
          surface().currentPosition != null,
    );
    const originalPosition = PdfPosition(
      6,
      fraction: .35,
      xFraction: .05,
      zoomRatio: 1.2,
    );
    expect(await drive(surface().goToAnchor(originalPosition)), true);
    final before = surface().currentPosition!;
    samePosition(before, originalPosition);
    await store.customStatement('VACUUM INTO ?', [
      p.join(root.path, 'before-navigation.sqlite'),
    ]);
    await sourceJump();
    final selected = (await surface().captureSelection(
      surface().controller.textSelectionDelegate,
    ))!;
    expect(selected.start, source.start);
    expect(selected.end, source.end);
    final flashedRects = surface().paintedNavigationHighlightRectCount;
    final savedRects = surface().paintedHighlightRectCount;
    expect(savedRects, greaterThan(0));
    final sourceState = surface(), sourceController = surface().controller;
    final sourcePosition = surface().currentPosition!;
    await shot(nativeV058PdfNavigationScreenshots[0]);
    await tester.pump(const Duration(seconds: 3));
    await until(
      tester,
      () async =>
          tester
                  .widget<PdfSurface>(find.byType(PdfSurface))
                  .navigationHighlight ==
              null &&
          surface().paintedNavigationHighlightRectCount == 0,
    );
    expect(surface(), same(sourceState));
    expect(surface().controller, same(sourceController));
    expect(surface().currentPosition!.page, sourcePosition.page);
    expect(
      surface().currentPosition!.fraction,
      closeTo(sourcePosition.fraction, .001),
    );
    final afterSelection = (await surface().captureSelection(
      surface().controller.textSelectionDelegate,
    ))!;
    expect(afterSelection.start, selected.start);
    expect(afterSelection.end, selected.end);
    expect(afterSelection.text, selected.text);
    expect(surface().paintedHighlightRectCount, savedRects);
    await shot(nativeV058PdfNavigationScreenshots[1]);
    final back = find.byKey(const ValueKey('return-reader-navigation'));
    await tap(back);
    await until(
      tester,
      () async =>
          surface().currentPosition?.page == before.page &&
          back.evaluate().isEmpty,
    );
    samePosition(surface().currentPosition!, before);
    final afterReturn = surface().currentPosition!;
    await shot(nativeV058PdfNavigationScreenshots[2]);
    // Return while the second flash is still active: invalidating its token
    // must clear it synchronously, rather than leave an un-fireable old timer.
    await sourceJump();
    expect(
      tester.widget<PdfSurface>(find.byType(PdfSurface)).navigationHighlight,
      isNotNull,
    );
    await tap(back);
    await until(
      tester,
      () async =>
          surface().currentPosition?.page == before.page &&
          back.evaluate().isEmpty,
    );
    expect(
      tester.widget<PdfSurface>(find.byType(PdfSurface)).navigationHighlight,
      isNull,
    );
    samePosition(surface().currentPosition!, before);
    // Revoke after the method's synchronous initial check, while it awaits
    // the actual SQLite range query, before native navigation can be adopted.
    var permitted = true;
    var permissionChecks = 0;
    final pending = surface().goToSource(
      source,
      permitted: () {
        permissionChecks++;
        return permitted;
      },
    );
    expect(permissionChecks, 1);
    permitted = false;
    expect(await drive(pending), false);
    expect(permissionChecks, greaterThanOrEqualTo(2));
    samePosition(surface().currentPosition!, before);
    final middle = (await store.pdfPage(book, 1))!;
    final later = (await store.pdfPage(book, 6))!;
    expect(await store.readRanges(book, middle.start, later.start), isEmpty);
    expect((await store.usageTotals()).attempts, 0);
    expect(factories, 0);
    final quote = (await store.quotes(book)).single;
    expect(quote.start, source.start);
    expect(quote.end, source.end);
    expect(quote.text, source.text);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 100));
    await drive(waitForPdfSurfaces());
    await store.customStatement('VACUUM INTO ?', [
      p.join(root.path, 'after-navigation.sqlite'),
    ]);
    final original = (await shelf.byId(book))!.book.path;
    expect('${await sha256.bind(File(original).openRead()).first}', hash);
    await File(p.join(root.path, 'fixture.json')).writeAsString(
      const JsonEncoder.withIndent('  ').convert({
        'version': '0.58.0+58',
        'schema': 32,
        'syntheticOnly': true,
        'scenario': 'pdf-navigation',
        'book': book,
        'fixture': 'fixtures/source.pdf',
        'original': p.relative(original, from: root.path).replaceAll('\\', '/'),
        'sourceSha256': hash,
        'sourceBytes': await fixture.length(),
        'pages': 8,
        'quote': {
          'start': source.start,
          'end': source.end,
          'text': source.text,
        },
        'unreadGap': {'start': middle.start, 'end': later.start},
        'expectedScreenshots': nativeV058PdfNavigationScreenshots,
        'integrationSourceSha256':
            '${await sha256.bind(File(p.join(sourceRoot, 'integration_test', 'v1_completion_reader_test.dart')).openRead()).first}',
        'integrationHelperSha256':
            '${await sha256.bind(File(p.join(sourceRoot, 'integration_test', 'reader_navigation_scenarios.dart')).openRead()).first}',
        'rawFileSha256': {'fixtures/source.pdf': hash},
      }),
    );
    await File(p.join(root.path, 'result.json')).writeAsString(
      const JsonEncoder.withIndent('  ').convert({
        'verified': true,
        'scenario': 'pdf-navigation',
        'syntheticOnly': true,
        'requestFactories': factories,
        'realApiRequests': 0,
        'screenshots': shots,
        'before': before.toJson(),
        'afterReturn': afterReturn.toJson(),
        'selectionBefore': {
          'start': selected.start,
          'end': selected.end,
          'text': selected.text,
        },
        'selectionAfter': {
          'start': afterSelection.start,
          'end': afterSelection.end,
          'text': afterSelection.text,
        },
        'navigationHighlightRects': flashedRects,
        'expiredNavigationHighlightRects': 0,
        'savedHighlightRectsBefore': savedRects,
        'savedHighlightRectsAfter': savedRects,
        'returnedWhileSecondHighlightActive': true,
        'cancelledBeforeNativeAdoption': true,
        'permissionChecksAcrossSqliteAwait': permissionChecks,
        'testWarmUpFramesWhilePumpWaits': true,
        'visualReview':
            'Required separately; PNG existence alone is not a visual result',
      }),
    );
    debugPrint('PDF058 navigation result: ${root.path}');
  } catch (error, stack) {
    await File(p.join(root.path, 'error.txt')).writeAsString('$error\n$stack');
    if (capture.currentContext != null) {
      await screenshot(capture, p.join(root.path, 'error.png'));
    }
    rethrow;
  } finally {
    tester.testTextInput.unregister();
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 100));
    await drive(waitForPdfSurfaces());
    await store.close();
  }
}
