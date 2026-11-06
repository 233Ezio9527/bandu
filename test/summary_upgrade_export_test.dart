import 'dart:io';
import 'dart:convert';

import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/library_backup.dart';
import 'package:bandu_reader/data/migration_snapshot.dart';
import 'package:bandu_reader/data/schema_version.dart';
import 'package:bandu_reader/ideas/repository.dart';
import 'package:bandu_reader/ideas/summary_export.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart';

import 'summary_edits_test.dart' show seedSummary;
import 'helpers/legacy_schema.dart';

void main() {
  test('schema25 upgrade preserves original snapshot and creates empty manual history', () async {
    final root = await Directory.systemTemp.createTemp(
      'bandu-summary-upgrade-',
    );
    final file = File('${root.path}/reader.sqlite');
    var store = ReaderStore(file);
    try {
      final book = await store.addBook('银狐', '/synthetic.txt');
      final run = await seedSummary(IdeaRepository(store), book);
      await store.close();
      final old = sqlite3.open(file.path);
      removeFutureFixtureTables(old, 25);
      old.execute('PRAGMA user_version=25');
      old.close();
      final snapshot = (await snapshotBeforeUpgrade(file.path))!;
      store = ReaderStore(file);
      expect((await IdeaRepository(store).run(run.id))!.content, 'AI 原稿');
      expect(await store.summaryEdits(run.id), isEmpty);
      await store.saveSummaryEdit(run.id, '升级后的整理稿');
      final preserved = sqlite3.open(snapshot, mode: OpenMode.readOnly);
      try {
        expect(
          preserved.select('PRAGMA user_version').single.values.single,
          25,
        );
        expect(
          preserved.select(
            "SELECT name FROM sqlite_master WHERE name='idea_summary_edits'",
          ),
          isEmpty,
        );
      } finally {
        preserved.close();
      }
      expect(
        (await store.customSelect('PRAGMA user_version').getSingle())
            .data
            .values
            .single,
        readerSchemaVersion,
      );
    } finally {
      await store.close();
      await root.delete(recursive: true);
    }
  });
  for (final corrupt in ['missing', 'oversized', 'wrong-kind']) {
    test('complete backup rejects $corrupt manual history', () async {
      final root = await Directory.systemTemp.createTemp(
        'bandu-summary-invalid-',
      );
      final store = ReaderStore(File('${root.path}/reader.sqlite'));
      try {
        final original = File('${root.path}/originals/source.txt');
        await original.parent.create(recursive: true);
        await original.writeAsString('原文');
        final book = await store.addBook('银狐', original.path);
        final run = await seedSummary(IdeaRepository(store), book);
        if (corrupt == 'missing') {
          await store.customStatement('DROP TABLE idea_summary_edits');
        } else if (corrupt == 'oversized') {
          await store.customStatement(
            'INSERT INTO idea_summary_edits(run_id,body,created) VALUES(?,?,?)',
            [run.id, '😀' * 32001, 'now'],
          );
        } else {
          await store.customStatement(
            "UPDATE idea_runs SET kind='discussion' WHERE id=?",
            [run.id],
          );
          await store.customStatement(
            'INSERT INTO idea_summary_edits(run_id,body,created) VALUES(?,?,?)',
            [run.id, '稿', 'now'],
          );
        }
        await expectLater(
          LibraryBackup(
            store,
            root,
            root,
          ).create(Directory('${root.path}/work')),
          throwsFormatException,
        );
      } finally {
        await store.close();
        await root.delete(recursive: true);
      }
    });
  }
  test('PDF export preserves long manual body and source snapshot with separate AI original', () async {
    final root = await Directory.systemTemp.createTemp('bandu-summary-pdf-');
    final store = ReaderStore(File('${root.path}/reader.sqlite'));
    try {
      final book = await store.addBook('银狐', '/synthetic.txt');
      final run = await seedSummary(IdeaRepository(store), book);
      await store.saveSummaryEdit(run.id, '人工整理。' * 3000 + '终点标记');
      final pdf = await exportSummaryPdf(
        store,
        Directory('${root.path}/export'),
        run.id,
        await File('assets/fonts/BanduReportSC-Regular.ttf').readAsBytes(),
      );
      expect(await pdf.length(), greaterThan(10000));
      expect(ascii.decode((await pdf.openRead(0, 5).first)), '%PDF-');
      expect((await IdeaRepository(store).run(run.id))!.content, 'AI 原稿');
    } finally {
      await store.close();
      await root.delete(recursive: true);
    }
  }, timeout: const Timeout(Duration(minutes: 2)));
}
