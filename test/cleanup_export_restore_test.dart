import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/data/cleanup_references.dart';
import 'package:bandu_reader/data/generated_cleanup.dart';
import 'package:bandu_reader/data/generated_cleanup_commit.dart';
import 'package:bandu_reader/data/library_backup.dart';
import 'package:bandu_reader/data/library_files.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/ideas/repository.dart';
import 'package:flutter_test/flutter_test.dart';

import 'book_storage_test.dart' show fixture;

void main() {
  test(
    'exports label removed AI bodies and complete backup restores markers, original ideas and manual edits',
    () => fixture((root, store, book) async {
      final notes = IdeaRepository(store);
      final note = await notes.add(book, '我的银狐点子需要保留', ['动物']);
      final run = await notes.createRun(
        bookId: book,
        kind: 'summary',
        question: '整理这些想法',
        snapshot: jsonEncode({
          'ids': [note.id],
          'notes': [note.snapshot()],
          'context': [],
        }),
        settings: '{}',
        model: 'synthetic',
      );
      await notes.output(run.id, '待清理的合成AI正文', 'complete', '', null);
      final edit = await store.saveSummaryEdit(run.id, '我的整理稿仍然可导出');
      final cleanup = GeneratedCleanup(store);
      final review = await CleanupReferenceScanner(cleanup)
          .scan([await cleanup.inspect(book, 'idea_run', run.id)]);
      await GeneratedCleanupCommitter(
        cleanup,
        available: () => true,
      ).commit(review);
      final md = await exportIdeas(
        store,
        Directory('${root.path}/markdown'),
        bookId: book,
      );
      final text = await md.readAsString();
      expect(text, contains('AI 正文已手动清理'));
      expect(text, contains(note.body));
      expect(text, contains(edit.body));
      expect(text, isNot(contains('待清理的合成AI正文')));
      final output = await exportIdeas(
        store,
        Directory('${root.path}/json'),
        bookId: book,
        json: true,
      );
      final json = jsonDecode(await output.readAsString()) as Map;
      final result = (json['runs'] as List).single as Map;
      expect(result['body_removed'], 1);
      expect(result['content'], isEmpty);
      final backup = LibraryBackup(store, root, root);
      final file = await backup.create(Directory('${root.path}/backup'));
      final inspected = await backup.inspect(file);
      final restored = ReaderStore(
        File('${inspected.directory}/reader.sqlite'),
      );
      try {
        expect(await restored.generatedRemoved('idea_run', run.id), isTrue);
        expect((await IdeaRepository(restored).run(run.id))!.content, isEmpty);
        expect((await IdeaRepository(restored).byId(note.id))!.body, note.body);
        expect((await restored.summaryEdit(edit.id))!.body, edit.body);
        expect(
          await restored.customSelect('PRAGMA foreign_key_check').get(),
          isEmpty,
        );
      } finally {
        await restored.close();
      }
    }),
  );
}
