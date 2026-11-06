// Synthetic Release-only workload. Never imported by the normal entry.
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';

import '../core/text_encoding.dart';
import '../data/book_import.dart';
import '../data/book_storage.dart';
import '../data/original_identity.dart';
import '../data/reader_store.dart';
import '../data/shelf_repository.dart';
import '../data/source_matching.dart';
import '../ui/book_versions_page.dart';
import '../ui/epub_surface.dart';
import '../ui/shelf_view.dart';

Future<void> runSourceVersionsProbe({
  required ReaderStore store,
  required Directory root,
  required Future<Element> Function(bool Function(Widget)) wait,
  required Future<void> Function(Duration) frames,
  required Future<void> Function(String) sample,
  String uniqueTail = '',
}) async {
  final shelf = ShelfRepository(store, root);
  final old = (await shelf.byId(1))!.book;
  if (old.units != 20000000 + uniqueTail.length ||
      (await shelf.page()).total != 1) {
    throw StateError('One trusted synthetic large book required');
  }
  final original = File(old.path),
      originals = Directory('${root.path}/originals');
  await wait((w) => w is ShelfView);
  await sample('source-versions-shelf-start');
  final unavailable = await OriginalIdentity(store, originals).fillLegacy();
  if (unavailable != 0 || await store.originalFingerprint(1) == null) {
    throw StateError('Legacy verification failed');
  }
  await sample('source-versions-legacy-verified');
  final before = await store.readingState(1),
      beforeRead = await store.readStatistics(1);
  final source = await store.selection(
    1,
    old.units - (uniqueTail.isEmpty ? 8192 : uniqueTail.length),
    old.units,
  );
  await store.saveQuote(source);
  const prefix = '新版新增序言。\n';
  Stream<List<int>> updated() async* {
    yield utf8.encode(prefix);
    yield* original.openRead();
  }

  final result = await BookImportJob(store, originals).run(
    '低内存原书更新.txt',
    updated(),
    updateBookId: 1,
    chooseEncoding: (_, _) async => TextEncoding.utf8,
  );
  if (!result.updated ||
      result.status != BookImportStatus.imported ||
      result.bookId == null) {
    throw StateError('Update failed: ${result.error}');
  }
  final next = result.bookId!;
  if ((await store.readingState(next)).offset != 0 ||
      (await store.readStatistics(next)).units != 0 ||
      (await store.readingState(1)).offset != before.offset ||
      (await store.readStatistics(1)).units != beforeRead.units) {
    throw StateError('Import changed read identity');
  }
  await sample('source-versions-large-update-published');
  FamilyStorageUsage? storage;
  final expectedBytes =
      await original.length() +
      await File((await shelf.byId(next))!.book.path).length();
  for (var round = 0; round < 4; round++) {
    storage = await BookStorage(store, root).familyUsage(next);
    if (storage.versions != 2 ||
        storage.currentBookId != next ||
        storage.exclusiveFiles != expectedBytes ||
        storage.unavailable != 0) {
      throw StateError(
        'Logical-book storage disagrees with retained originals',
      );
    }
    await sample('source-versions-family-storage-$round');
  }
  var scanned = 0;
  final match = await SourceMatcher(store, shelf).matchCurrent(
    source,
    canUse: (_) async => true,
    onProgress: (done, _) => scanned = done,
  );
  if (match.status != SourceMatchStatus.matched &&
      match.status != SourceMatchStatus.ambiguous) {
    throw StateError('Exact source matching failed');
  }
  if (match.source != null &&
      match.source!.start != source.start + prefix.length) {
    throw StateError('Incorrect source mapping');
  }
  if (uniqueTail.isNotEmpty &&
      (match.status != SourceMatchStatus.matched ||
          scanned < old.units + prefix.length)) {
    throw StateError(
      'Unique end-of-book reference was not checked across the full new source',
    );
  }
  await sample('source-versions-large-match');
  final shelfElement = await wait((w) => w is ShelfView);
  await ((shelfElement as StatefulElement).state as ShelfViewState).refresh();
  final open = await wait(
    (w) => w is InkWell && w.key == ValueKey('shelf-open-$next'),
  );
  (open.widget as InkWell).onTap!();
  await wait((w) => w is EpubSurface && w.window.bookId == next);
  await sample('source-versions-new-reader');
  for (var cycle = 0; cycle < 4; cycle++) {
    for (final id in [1, next]) {
      final menu = await wait(
        (w) => w is PopupMenuButton<String> && w.tooltip == '更多',
      );
      (menu.widget as PopupMenuButton<String>).onSelected!('sourceVersions');
      await wait((w) => w is BookVersionsPage);
      await sample('source-versions-history-$cycle-$id');
      final row = await wait(
        (w) =>
            w is ListTile &&
            w.key == ValueKey('source-version-$id') &&
            w.onTap != null,
      );
      (row.widget as ListTile).onTap!();
      await wait((w) => w is EpubSurface && w.window.bookId == id);
      await sample('source-versions-reader-$cycle-$id');
    }
  }
  final back = await wait((w) => w is IconButton && w.tooltip == '返回书架');
  (back.widget as IconButton).onPressed!();
  await wait((w) => w is InkWell && w.key == ValueKey('shelf-open-$next'));
  await sample('source-versions-final-shelf');
  if ((await store.quotes(1)).single.text != source.text ||
      (await shelf.page()).total != 1 ||
      (await store.usageTotals()).attempts != 0) {
    throw StateError('Original reference or usage changed');
  }
  await File('${root.path}/source-versions-probe.json').writeAsString(
    jsonEncode({
      'verified': true,
      'synthetic': true,
      'schema': store.schemaVersion,
      'cycles': 4,
      'oldBookId': 1,
      'newBookId': next,
      'oldUnits': old.units,
      'newUnits': old.units + prefix.length,
      'oldPath': original.path,
      'newPath': (await shelf.byId(next))!.book.path,
      'prefix': prefix,
      'initialOldOffset': before.offset,
      'importPreservedReadRanges': true,
      'newInitialReadUnits': 0,
      'quoteStart': source.start,
      'quoteEnd': source.end,
      'matchStatus': match.status.name,
      'matchStart': match.source?.start,
      'scannedUnits': scanned,
      'familyStorageVersions': storage!.versions,
      'familyStorageOriginalBytes': storage.exclusiveFiles,
      'familyStorageContentBytes': storage.contentBytes,
      'familyStorageRounds': 4,
      'realRequests': 0,
      'noForcedGcOrWorkingSetTrimming': true,
    }),
  );
  await frames(const Duration(milliseconds: 100));
}
