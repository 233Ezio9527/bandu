// Complete-application synthetic Release workload; absent from the normal entry.
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:sqlite3/sqlite3.dart' as sqlite;

import '../data/book_import.dart';
import '../data/library_backup.dart';
import '../data/original_identity.dart';
import '../data/reader_store.dart';
import '../data/shelf_repository.dart';
import '../ui/book_storage_page.dart';
import '../ui/book_versions_page.dart';
import '../ui/continuous_reader.dart';
import '../ui/epub_surface.dart';
import '../ui/generated_cleanup_page.dart';
import '../ui/library_maintenance.dart';
import '../ui/source_cleanup_page.dart';
import '../ui/shelf_view.dart';
import 'disposal_wait.dart';

Future<void> runContentCleanupProbe({
  required ReaderStore store,
  required Directory root,
  required Future<Element> Function(bool Function(Widget)) wait,
  required Future<void> Function(Duration) frames,
  required Future<void> Function(String) sample,
}) async {
  final input = jsonDecode(
    await File('${root.path}/memory-probe-input.json').readAsString(),
  ) as Map;
  if (input['synthetic'] != true ||
      input['contentCleanupOnly'] != true ||
      input['payloadConstructionBeforeAppLaunch'] != true ||
      input['realRequests'] != 0 ||
      input['generatedRecords'] != 1000 ||
      input['generatedPayloadBytes'] != 67436000 ||
      input['largestGeneratedBytes'] != 3500000 ||
      input['cycles'] != 4) {
    throw StateError('Explicit fresh synthetic cleanup fixture required');
  }
  final shelf = ShelfRepository(store, root),
      originals = Directory('${root.path}/originals');
  final books = await store.books();
  if (books.length != 1 ||
      books.single.id != 1 ||
      books.single.units != 20000000) {
    throw StateError('One trusted 20M-unit source required');
  }
  final original = File(books.single.path);
  const expectedHash =
      '68dcc77ddd6b9e92db4ad45fa3596920cf3c0b18a0e097d52d2c518f00d1f8bb';
  if (await original.length() != 56800000 ||
      (await sha256.bind(original.openRead()).first).toString() !=
          expectedHash) {
    throw StateError('Synthetic source identity mismatch');
  }
  final initial = await store.customSelect(
    '''SELECT count(*) rows,
    sum(octet_length(content)) bytes,max(octet_length(content)) largest FROM ai_explanations''',
  ).getSingle();
  if (initial.read<int>('rows') != 1000 ||
      initial.read<int>('bytes') != 67436000 ||
      initial.read<int>('largest') != 3500000 ||
      (await store
                  .customSelect('SELECT count(*) n FROM removed_generated')
                  .getSingle())
              .read<int>('n') !=
          0 ||
      (await store.customSelect('SELECT count(*) n FROM ideas').getSingle())
              .read<int>('n') !=
          20 ||
      (await store.usageTotals()).attempts != 0) {
    throw StateError('Fresh prebuilt result fixture is incomplete or reused');
  }
  await sample('cleanup-migrated-metadata-start');
  if (await OriginalIdentity(store, originals).fillLegacy() != 0) {
    throw StateError('Synthetic legacy source could not be fingerprinted');
  }
  final usage = await store.beginUsageAttempt(
    bookId: 1,
    callId: 'synthetic-cleanup-retained-history',
    attempt: 1,
    task: 'explain',
    profileId: 'cleanup056',
    profileName: '离线清理验证',
    model: 'synthetic',
    inputBytes: 24,
    messageCount: 2,
    outputLimit: 100,
  );
  await store.updateUsageAttempt(
    usage,
    outputBytes: 48,
    reportedTotal: 37,
    reportedInput: 21,
    reportedOutput: 16,
    state: 'complete',
  );
  Future<String> personalDigest() async {
    final data = <String, Object>{};
    for (final query in const {
      'notes': 'SELECT id,book_id,body,explanation_id,excerpt FROM ideas ORDER BY id',
      'ideaDrafts': 'SELECT name,body FROM idea_drafts ORDER BY name',
      'aiDrafts': 'SELECT topic_id,body FROM ai_drafts ORDER BY topic_id',
      'quotes': 'SELECT id,book_id,start,end,body FROM quotes ORDER BY id',
      'usage': 'SELECT * FROM ai_usage_attempts ORDER BY id',
    }.entries) {
      data[query.key] = (await store.customSelect(query.value).get())
          .map((row) => row.data)
          .toList();
    }
    return sha256.convert(utf8.encode(jsonEncode(data))).toString();
  }

  final personalBefore = await personalDigest();
  List<Element> within(Element page, bool Function(Widget) predicate) {
    final found = <Element>[];
    void visit(Element node) {
      if (predicate(node.widget)) {
        found.add(node);
      }
      node.visitChildElements(visit);
    }

    visit(page);
    return found;
  }

  Future<Element> lazy(Element page, bool Function(Widget) predicate) async {
    ScrollableState? scroll;
    void findScroll(Element element) {
      if (element is StatefulElement && element.state is ScrollableState) {
        scroll ??= element.state as ScrollableState;
      }
      element.visitChildElements(findScroll);
    }

    findScroll(page);
    final deadline = DateTime.now().add(const Duration(seconds: 45));
    while (DateTime.now().isBefore(deadline)) {
      final found = within(page, predicate);
      if (found.isNotEmpty) {
        return found.first;
      }
      if (scroll == null || !scroll!.position.hasContentDimensions) {
        await frames(const Duration(milliseconds: 100));
        findScroll(page);
        continue;
      }
      final position = scroll!.position;
      position.jumpTo(
        position.pixels >= position.maxScrollExtent
            ? position.minScrollExtent
            : (position.pixels + position.viewportDimension * .7).clamp(
                0,
                position.maxScrollExtent,
              ),
      );
      await frames(const Duration(milliseconds: 100));
    }
    throw StateError('Synthetic lazy cleanup control not found');
  }

  Future<void> button(Element page, Key key) async {
    final element = await lazy(
      page,
      (w) => w is ButtonStyleButton && w.key == key && w.onPressed != null,
    );
    (element.widget as ButtonStyleButton).onPressed!();
    await frames(const Duration(milliseconds: 200));
  }

  Future<void> closed(Element page, Type type) async {
    final navigator = Navigator.of(page);
    navigator.pop();
    await waitForDiagnosticDisposal(
      root: navigator.context as Element,
      matches: (w) => w.runtimeType == type,
      frames: frames,
    );
  }

  Future<Element> storageFor(int bookId) async {
    final menu = await wait(
      (w) => w is PopupMenuButton<String> && w.tooltip == '更多',
    );
    (menu.widget as PopupMenuButton<String>).onSelected!('storage');
    final label = await wait((w) => w is Text && w.data == '逐书存储与缓存');
    ButtonStyleButton? control;
    label.visitAncestorElements((element) {
      if (element.widget is ButtonStyleButton) {
        control = element.widget as ButtonStyleButton;
        return false;
      }
      return true;
    });
    if (control?.onPressed == null) {
      throw StateError('Storage navigation is unavailable');
    }
    control!.onPressed!();
    final page = await wait((w) => w is BookStoragePage);
    final title = (await shelf.byId(bookId))!.book.title;
    final row = await lazy(
      page,
      (w) =>
          w is ListTile &&
          w.title is Text &&
          (w.title as Text).data == title &&
          w.onTap != null,
    );
    (row.widget as ListTile).onTap!();
    return wait((w) => w is BookStorageDetailPage && w.bookId == bookId);
  }

  final open = await wait(
    (w) => w is InkWell && w.key == const ValueKey('shelf-open-1'),
  );
  await sample('cleanup-shelf-1000-existing-results');
  (open.widget as InkWell).onTap!();
  await wait((w) => w is ContinuousReader && w.bookId == 1);
  await wait((w) => w is EpubSurface && w.window.bookId == 1);
  await sample('cleanup-large-reader-open');
  var detail = await storageFor(1);
  final cleared = <int>[], logicalBytes = <int>[];
  var maximumMountedMetadataRows = 0;
  for (var cycle = 0; cycle < 4; cycle++) {
    await button(detail, const ValueKey('book-storage-generated-cleanup'));
    final page = await wait((w) => w is GeneratedCleanupScreen);
    for (var before = 0; before < cycle; before++) {
      final next = await lazy(
        page,
        (w) => w is IconButton && w.tooltip == '下一页生成记录' && w.onPressed != null,
      );
      (next.widget as IconButton).onPressed!();
      await frames(const Duration(milliseconds: 350));
    }
    final firstId = 1000 - cycle * 20;
    await lazy(
      page,
      (w) =>
          w is CheckboxListTile &&
          w.key == ValueKey('generated-row-explanation:$firstId'),
    );
    await sample('cleanup-metadata-page-$cycle');
    for (var id = firstId; id > firstId - 20; id--) {
      final row = await lazy(
        page,
        (w) =>
            w is CheckboxListTile &&
            w.key == ValueKey('generated-row-explanation:$id') &&
            w.onChanged != null,
      );
      (row.widget as CheckboxListTile).onChanged!(true);
      await frames(const Duration(milliseconds: 60));
      final mounted = within(page, (w) => w is CheckboxListTile).length;
      if (mounted > 20) {
        throw StateError('Cleanup metadata page mounted more than twenty rows');
      }
      if (mounted > maximumMountedMetadataRows) {
        maximumMountedMetadataRows = mounted;
      }
    }
    await button(page, const ValueKey('generated-cleanup-review'));
    await wait(
      (w) =>
          w is FilledButton &&
          w.key == const ValueKey('generated-cleanup-commit') &&
          w.onPressed != null,
    );
    await sample('cleanup-reference-preview-$cycle');
    // Cancel the concrete confirmation; no generated payload or marker changes.
    await button(page, const ValueKey('generated-cleanup-commit'));
    final cancel = await wait(
      (w) =>
          w is TextButton &&
          w.child is Text &&
          (w.child as Text).data == '返回检查',
    );
    (cancel.widget as TextButton).onPressed!();
    await frames(const Duration(milliseconds: 400));
    if ((await store
                .customSelect('SELECT count(*) n FROM removed_generated')
                .getSingle())
            .read<int>('n') !=
        cleared.length) {
      throw StateError('Cancelling a preview changed the database');
    }
    await sample('cleanup-preview-cancelled-$cycle');
    await button(page, const ValueKey('generated-cleanup-commit'));
    final confirm = await wait(
      (w) =>
          w is FilledButton &&
          w.key == const ValueKey('generated-cleanup-confirm'),
    );
    (confirm.widget as FilledButton).onPressed!();
    await waitForDiagnosticDisposal(
      root: Navigator.of(detail).context as Element,
      matches: (w) => w is GeneratedCleanupScreen,
      frames: frames,
    );
    cleared.addAll([for (var id = firstId; id > firstId - 20; id--) id]);
    final metadata = await store.customSelect(
      '''SELECT count(*) rows,sum(payload_bytes) bytes
      FROM removed_generated WHERE kind='explanation' ''',
    ).getSingle();
    if (metadata.read<int>('rows') != cleared.length ||
        await personalDigest() != personalBefore) {
      throw StateError(
        'Cleanup lost user records or selected the wrong result set',
      );
    }
    logicalBytes.add(metadata.read<int>('bytes'));
    await sample('cleanup-committed-and-history-retained-$cycle');
  }
  final residual = await store.customSelect(
    '''SELECT count(*) rows,sum(octet_length(content)) bytes
    FROM ai_explanations WHERE status='complete' ''',
  ).getSingle();
  if (cleared.length != 80 ||
      logicalBytes.last != 8556000 ||
      residual.read<int>('rows') != 920 ||
      residual.read<int>('bytes') != 58880000) {
    throw StateError(
      'Selected generated payload totals disagree with the prepared fixture',
    );
  }
  await closed(detail, BookStorageDetailPage);
  final storagePage = await wait((w) => w is BookStoragePage);
  await closed(storagePage, BookStoragePage);
  final maintenance = await wait((w) => w is LibraryMaintenancePage);
  await closed(maintenance, LibraryMaintenancePage);
  final back = await wait(
    (w) => w is IconButton && w.tooltip == '返回书架' && w.onPressed != null,
  );
  (back.widget as IconButton).onPressed!();
  final shelfPage = await wait((w) => w is ShelfView);
  await sample('cleanup-large-reader-closed');
  const currentText = '第一章 合成小新版\n\n这份新版原文继续保留，旧版引用不能自动改指到这里。';
  final imported = await BookImportJob(
    store,
    originals,
  ).run('清理验证小新版.txt', Stream.value(utf8.encode(currentText)), updateBookId: 1);
  if (!imported.updated ||
      imported.status != BookImportStatus.imported ||
      imported.bookId == null) {
    throw StateError('Synthetic source update failed: ${imported.error}');
  }
  final nextBook = imported.bookId!;
  final currentFile = File((await shelf.byId(nextBook))!.book.path);
  final currentHash = (await sha256.bind(currentFile.openRead()).first)
      .toString();
  await ((shelfPage as StatefulElement).state as ShelfViewState).refresh();
  final currentOpen = await wait(
    (w) => w is InkWell && w.key == ValueKey('shelf-open-$nextBook'),
  );
  (currentOpen.widget as InkWell).onTap!();
  await wait((w) => w is EpubSurface && w.window.bookId == nextBook);
  await sample('cleanup-small-current-reader-open');
  final currentDetail = await storageFor(nextBook);
  await button(currentDetail, const ValueKey('family-version-breakdown'));
  final versions = await wait((w) => w is BookVersionsPage);
  final oldRow = await lazy(
    versions,
    (w) =>
        w is ListTile &&
        w.key == const ValueKey('source-version-1') &&
        w.onTap != null,
  );
  (oldRow.widget as ListTile).onTap!();
  detail = await wait((w) => w is BookStorageDetailPage && w.bookId == 1);
  await button(detail, const ValueKey('book-storage-source-cleanup'));
  final sourcePage = await wait((w) => w is SourceCleanupScreen);
  await button(sourcePage, const ValueKey('source-cleanup-review'));
  await wait(
    (w) =>
        w is FilledButton &&
        w.key == const ValueKey('source-cleanup-commit') &&
        w.onPressed != null,
  );
  await sample('cleanup-old-source-preview-20m');
  await button(sourcePage, const ValueKey('source-cleanup-commit'));
  final sourceCancel = await wait(
    (w) =>
        w is TextButton && w.child is Text && (w.child as Text).data == '返回检查',
  );
  (sourceCancel.widget as TextButton).onPressed!();
  await frames(const Duration(milliseconds: 400));
  if (await store.sourceRemoved(1) || !await original.exists()) {
    throw StateError('Cancelled source cleanup changed the source');
  }
  await sample('cleanup-old-source-cancelled');
  await button(sourcePage, const ValueKey('source-cleanup-review'));
  await wait(
    (w) =>
        w is FilledButton &&
        w.key == const ValueKey('source-cleanup-commit') &&
        w.onPressed != null,
  );
  await button(sourcePage, const ValueKey('source-cleanup-commit'));
  final sourceConfirm = await wait(
    (w) =>
        w is FilledButton && w.key == const ValueKey('source-cleanup-confirm'),
  );
  (sourceConfirm.widget as FilledButton).onPressed!();
  await waitForDiagnosticDisposal(
    root: Navigator.of(detail).context as Element,
    matches: (w) => w is SourceCleanupScreen,
    frames: frames,
  );
  if (!await store.sourceRemoved(1) ||
      await original.exists() ||
      (await store
                  .customSelect('SELECT count(*) n FROM blocks WHERE book_id=1')
                  .getSingle())
              .read<int>('n') !=
          0 ||
      (await sha256.bind(currentFile.openRead()).first).toString() !=
          currentHash ||
      (await store.selection(nextBook, 0, currentText.length)).text !=
          currentText ||
      await personalDigest() != personalBefore) {
    throw StateError(
      'Source cleanup changed current text, user records or immutable reference identities',
    );
  }
  await sample('cleanup-old-source-committed');
  final backup = await LibraryBackup(
    store,
    root,
    root,
  ).create(Directory('${root.path}/backup-export'));
  await sample('cleanup-full-backup-created');
  final restored = await LibraryBackup(store, root, root).inspect(backup);
  final db = sqlite.sqlite3.open(
    '${restored.directory}/reader.sqlite',
    mode: sqlite.OpenMode.readOnly,
  );
  try {
    if (restored.books != 2 ||
        restored.logicalBooks != 1 ||
        restored.includesCredentials ||
        db.select('SELECT count(*) n FROM removed_generated').single['n'] !=
            80 ||
        db
                .select(
                  'SELECT count(*) n FROM removed_sources WHERE book_id=1',
                )
                .single['n'] !=
            1 ||
        db.select('SELECT count(*) n FROM ai_explanations').single['n'] !=
            1000 ||
        db.select('SELECT count(*) n FROM ideas').single['n'] != 20 ||
        db
                .select('SELECT reported_total FROM ai_usage_attempts')
                .single['reported_total'] !=
            37 ||
        db.select('PRAGMA foreign_key_check').isNotEmpty) {
      throw StateError(
        'Inspected full backup lost cleanup markers or retained history',
      );
    }
  } finally {
    db.close();
  }
  if ((await activeLibrary(root)).path != root.path ||
      (await store.usageTotals()).attempts != 1 ||
      await personalDigest() != personalBefore) {
    throw StateError('Backup activated a library or changed historical usage');
  }
  await sample('cleanup-backup-inspected-not-activated');
  await File('${root.path}/content-cleanup-probe.json').writeAsString(
    jsonEncode({
      'verified': true,
      'synthetic': true,
      'schema': store.schemaVersion,
      'migrationFrom': input['schema'],
      'sourceUnitsBefore': 20000000,
      'sourceBytesBefore': 56800000,
      'sourceSha256Before': expectedHash,
      'generatedRecordsBefore': 1000,
      'generatedPayloadBytesBefore': 67436000,
      'largestPrebuiltPayloadBytes': 3500000,
      'maximumMountedMetadataRows': maximumMountedMetadataRows,
      'cycles': 4,
      'clearedResultIds': cleared,
      'clearedLogicalBytesByCycle': logicalBytes,
      'remainingCompleteResults': residual.read<int>('rows'),
      'remainingGeneratedPayloadBytes': residual.read<int>('bytes'),
      'personalRecordsDigestBefore': personalBefore,
      'personalRecordsDigestAfter': await personalDigest(),
      'currentBookId': nextBook,
      'currentSource': currentFile.path,
      'currentSourceSha256': currentHash,
      'oldOriginalDeleted': !await original.exists(),
      'oldCanonicalRowsAfter': 0,
      'historicalUsageAttempts': 1,
      'historicalReportedTokens': 37,
      'backup': backup.path,
      'backupBytes': await backup.length(),
      'inspectedDirectory': restored.directory,
      'backupActivated': false,
      'newSyntheticStreamRequests': 0,
      'realApiRequests': 0,
      'callbackActionsNotPhysicalGestures': true,
      'noForcedGcOrWorkingSetTrimming': true,
    }),
  );
  await frames(const Duration(milliseconds: 100));
}
