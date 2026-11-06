// Complete-application synthetic Release workload. Normal entry excludes it.
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:sqlite3/sqlite3.dart' as sqlite;

import '../data/library_backup.dart';
import '../data/original_identity.dart';
import '../data/reader_store.dart';
import '../data/selective_restore.dart';
import '../ui/continuous_reader.dart';
import '../ui/epub_surface.dart';
import '../ui/selective_restore_dialog.dart';
import '../ui/library_maintenance.dart';

Future<void> runSelectiveRestoreProbe({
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
      input['selectiveRestoreOnly'] != true ||
      input['generatedRecords'] != 1000 ||
      input['generatedPayloadBytes'] != 67436000 ||
      input['largestGeneratedBytes'] != 3500000 ||
      input['cycles'] != 4 ||
      input['payloadConstructionBeforeAppLaunch'] != true ||
      input['realRequests'] != 0) {
    throw StateError('Fresh synthetic selective-restore fixture required');
  }
  const expected =
      '68dcc77ddd6b9e92db4ad45fa3596920cf3c0b18a0e097d52d2c518f00d1f8bb';
  final books = await store.books();
  if (books.length != 1 || books.single.units != 20000000) {
    throw StateError('One trusted large source required');
  }
  final source = File(books.single.path);
  if (await source.length() != 56800000 ||
      '${await sha256.bind(source.openRead()).first}' != expected) {
    throw StateError('Source identity mismatch');
  }
  if (await OriginalIdentity(
        store,
        Directory('${root.path}/originals'),
      ).fillLegacy() !=
      0) {
    throw StateError('Original fingerprint missing');
  }
  final open = await wait(
    (w) => w is InkWell && w.key == const ValueKey('shelf-open-1'),
  );
  (open.widget as InkWell).onTap!();
  await wait((w) => w is ContinuousReader && w.bookId == 1);
  await wait((w) => w is EpubSurface && w.window.bookId == 1);
  await frames(const Duration(seconds: 3));
  await sample('restore-reader-large-source-ready');
  final menu = await wait(
    (w) => w is PopupMenuButton<String> && w.tooltip == '更多',
  );
  (menu.widget as PopupMenuButton<String>).onSelected!('storage');
  final maintenance = await wait((w) => w is LibraryMaintenancePage);
  await frames(const Duration(seconds: 1));
  await sample('restore-maintenance-route-ready');
  Future<String> personal() async {
    final data = <String, Object>{};
    for (final table in [
      'ideas',
      'idea_drafts',
      'ai_drafts',
      'quotes',
      'ai_usage_attempts',
    ]) {
      data[table] =
          (await store.customSelect('SELECT * FROM $table ORDER BY 1').get())
              .map((r) => r.data)
              .toList();
    }
    return '${sha256.convert(utf8.encode(jsonEncode(data)))}';
  }

  final before = await personal();
  final backup = LibraryBackup(store, root, root);
  final work = Directory('${root.path}/selective-export');
  await sample('restore-before-large-export');
  final archive = await backup.create(work);
  final archiveDigest = '${await sha256.bind(archive.openRead()).first}';
  await sample('restore-large-export-complete');
  final cycles = <Map<String, Object>>[];
  var mountedRows = 0;
  String? retained;
  for (var cycle = 0; cycle < 4; cycle++) {
    final preview = await backup.inspect(archive);
    if (preview.metadata['archiveSha256'] != archiveDigest) {
      throw StateError('Archive provenance mismatch');
    }
    final service = SelectiveRestore(store, root, root);
    final dialog = showSelectiveRestoreDialog(
      maintenance,
      service: service,
      backup: preview,
    );
    final control = await wait(
      (w) =>
          w is DropdownButtonFormField<RestoreAction> &&
          w.key == const ValueKey('restore-action-1') &&
          w.onChanged != null,
    );
    (control.widget as DropdownButtonFormField<RestoreAction>).onChanged!(
      RestoreAction.copy,
    );
    await frames(const Duration(milliseconds: 150));
    var rows = 0;
    void visit(Element e) {
      if (e.widget.key == const ValueKey('restore-family-1')) rows++;
      e.visitChildElements(visit);
    }

    visit(WidgetsBinding.instance.rootElement!);
    mountedRows = mountedRows > rows ? mountedRows : rows;
    final reviewButton = await wait(
      (w) =>
          w is FilledButton &&
          w.key == const ValueKey('selective-restore-review') &&
          w.onPressed != null,
    );
    (reviewButton.widget as FilledButton).onPressed!();
    await wait(
      (w) =>
          w is FilledButton &&
          w.key == const ValueKey('selective-restore-prepare') &&
          w.onPressed != null,
    );
    await sample('restore-dependency-ui-$cycle');
    final cancel = await wait(
      (w) =>
          w is TextButton &&
          w.child is Text &&
          (w.child! as Text).data == '取消合并' &&
          w.onPressed != null,
    );
    (cancel.widget as TextButton).onPressed!();
    if (await dialog != null) {
      throw StateError('Review cancellation prepared a library');
    }
    if (!maintenance.mounted) {
      throw StateError('Maintenance route unexpectedly disposed');
    }
    await frames(const Duration(milliseconds: 200));
    final watch = Stopwatch()..start();
    final reviewed = await service.review(preview, [
      const RestoreDecision(familyId: 1, action: RestoreAction.copy),
    ]);
    if (!reviewed.canPrepare || reviewed.selectedBooks != 1) {
      throw StateError('Unexpected restore dependencies');
    }
    await sample('restore-reviewed-$cycle');
    final merged = await service.prepare(preview, reviewed);
    await sample('restore-prepared-$cycle');
    final db = sqlite.sqlite3.open(
      '${merged.directory}/reader.sqlite',
      mode: sqlite.OpenMode.readOnly,
    );
    late int newBook;
    try {
      if (db.select('PRAGMA foreign_key_check').isNotEmpty ||
          db.select('SELECT count(*) n FROM books').single['n'] != 2 ||
          db.select('SELECT count(*) n FROM ai_explanations').single['n'] !=
              2000 ||
          db
                  .select(
                    'SELECT sum(octet_length(content)) n FROM ai_explanations',
                  )
                  .single['n'] !=
              134872000 ||
          db.select('SELECT count(*) n FROM ideas').single['n'] != 40 ||
          db.select('SELECT count(*) n FROM file_cleanup').single['n'] != 0) {
        throw StateError('Merged large payload or personal records lost');
      }
      newBook = db.select('SELECT max(id) n FROM books').single['n'] as int;
      final imported =
          db.select('SELECT path FROM books WHERE id=?', [
                newBook,
              ]).single['path']
              as String;
      if ('${await sha256.bind(File(imported).openRead()).first}' != expected) {
        throw StateError('Copied original changed');
      }
    } finally {
      db.close();
    }
    if (await personal() != before ||
        (await activeLibrary(root)).path != root.path) {
      throw StateError('Preparing changed active library');
    }
    cycles.add({
      'cycle': cycle,
      'elapsedMs': watch.elapsedMilliseconds,
      'newBookId': newBook,
      'preparedDatabaseSha256':
          '${await sha256.bind(File('${merged.directory}/reader.sqlite').openRead()).first}',
      'preparedDirectory': merged.directory,
      'archiveSha256': archiveDigest,
      'books': 2,
      'generatedRecords': 2000,
      'activated': false,
    });
    preview.discardCredentials();
    await backup.discardPrepared(preview);
    if (cycle < 3) {
      await service.discardPrepared(merged);
    } else {
      retained = merged.directory;
    }
    await frames(const Duration(milliseconds: 250));
    await sample('restore-discarded-$cycle');
  }
  if (await personal() != before ||
      '${await sha256.bind(source.openRead()).first}' != expected) {
    throw StateError('Original library changed');
  }
  await File('${root.path}/selective-restore-probe.json').writeAsString(
    jsonEncode({
      'verified': true,
      'synthetic': true,
      'cycles': cycles,
      'cycleCount': 4,
      'sourceUnits': 20000000,
      'sourceBytes': 56800000,
      'sourceSha256': expected,
      'generatedRecords': 1000,
      'generatedPayloadBytes': 67436000,
      'largestPrebuiltPayloadBytes': 3500000,
      'maximumMountedFamilyRows': mountedRows,
      'archive': archive.path,
      'archiveSha256': archiveDigest,
      'retainedPreparedDirectory': retained!,
      'personalDigestBefore': before,
      'personalDigestAfter': await personal(),
      'backupActivated': false,
      'realApiRequests': 0,
      'newSyntheticStreamRequests': 0,
      'callbackActionsNotPhysicalGestures': true,
      'noForcedGcOrWorkingSetTrimming': true,
      'onlyFinalPreparedSnapshotRetained': true,
    }),
  );
  await sample('restore-complete-original-library-retained');
}
