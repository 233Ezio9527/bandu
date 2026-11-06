import 'package:bandu_reader/data/schema_version.dart';

import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/core/read_scope.dart';
import 'package:bandu_reader/core/recall.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/migration_snapshot.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart';

import 'helpers/legacy_schema.dart';

void main() {
  test('schema17 upgrade preserves parsed originals and rebuilds local search without generating usage', () async {
    final root = await Directory.systemTemp.createTemp(
      'bandu-v17-material-upgrade-',
    );
    final original = File('${root.path}/book.txt'),
        file = File('${root.path}/reader.sqlite');
    const text = '银狐在桥边等待旅人。';
    await original.writeAsString(text);
    String hash(String s) => sha256.convert(utf8.encode(s)).toString();
    var store = ReaderStore(file);
    try {
      final book = await store.addBook('升级样本', original.path);
      await store.addBlocks(book, [const TextBlock(0, 0, text)]);
      await store.setState(book, 'ready');
      final job = await store.createAnalysisJob(
        bookId: book,
        mode: 'full',
        units: text.length,
        revision: 0,
        tokenLimit: 0,
        totalSegments: 1,
        focus: '',
        source: {},
        estimate: {},
      );
      await store.appendAnalysisSegments(job, [
        AnalysisSegmentDraft(0, 0, text.length, hash(text)),
      ]);
      await store.finishAnalysisPreparation(job);
      final segment = (await store.nextAnalysisSegment(job, full: true))!;
      final output = await store.createAnalysisOutput(
        segment.id,
        hash('input'),
        {
          'bookId': book,
          'start': 0,
          'end': text.length,
          'text': text,
          'hidden': [],
        },
        {},
        {},
      );
      await store.finishAnalysisOutput(
        output,
        '{"summary":"银狐等候旅人。","facts":[]}',
        '银狐等候旅人。',
        [],
      );
      await store.markRead(book, [SourceRange(0, text.length)]);
      await store.close();
      final legacy = sqlite3.open(file.path);
      try {
        removeFutureFixtureTables(legacy, 17);
        legacy.execute('PRAGMA user_version=17');
      } finally {
        legacy.close();
      }
      final backup = await snapshotBeforeUpgrade(file.path);
      expect(backup, isNotNull);
      final snapshot = sqlite3.open(backup!);
      try {
        expect(snapshot.select('PRAGMA user_version').single.values.single, 17);
        expect(
          snapshot
              .select('SELECT summary FROM analysis_outputs')
              .single['summary'],
          '银狐等候旅人。',
        );
      } finally {
        snapshot.close();
      }
      store = ReaderStore(file);
      expect(
        (await store.customSelect('PRAGMA user_version').getSingle())
            .data
            .values
            .single,
        readerSchemaVersion,
      );
      expect(
        (await store
                .customSelect('SELECT COUNT(*) n FROM analysis_search')
                .getSingle())
            .read<int>('n'),
        0,
      );
      final hits = await store.searchAnalysis(
        RecallAccess(bookId: book, position: text.length, historical: false),
        '银狐',
      );
      expect(hits.single.outputId, output);
      expect((await store.usageTotals()).attempts, 0);
      expect(await store.reports(book), isEmpty);
      expect(
        await store.customSelect('PRAGMA foreign_key_check').get(),
        isEmpty,
      );
      expect(await original.readAsString(), text);
    } finally {
      await store.close();
      await root.delete(recursive: true);
    }
  });
}
