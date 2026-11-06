import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/library_files.dart';
import 'package:bandu_reader/data/library_backup.dart';
import 'package:bandu_reader/data/shelf_repository.dart';
import 'package:bandu_reader/ideas/repository.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

Future<IdeaRun> seedSummary(
  IdeaRepository notes,
  int book, {
  String kind = 'summary',
  String status = 'complete',
}) async {
  final note = await notes.add(book, '原始银狐点子', ['动物']);
  final run = await notes.createRun(
    bookId: book,
    kind: kind,
    question: '整理',
    snapshot: jsonEncode({
      'notes': [
        {'id': note.id, 'body': note.body, 'excerpt': ''},
      ],
    }),
    settings: '{}',
    model: 'synthetic',
  );
  await notes.output(run.id, 'AI 原稿', status, '', null);
  return (await notes.run(run.id))!;
}

void main() {
  late ReaderStore store;
  late IdeaRepository notes;
  late int book;
  late IdeaRun run;
  setUp(() async {
    store = ReaderStore.forTest(NativeDatabase.memory());
    notes = IdeaRepository(store);
    book = await store.addBook('银狐', '/synthetic.txt');
    run = await seedSummary(notes, book);
  });
  tearDown(() async => store.close());
  test(
    'manual revisions preserve AI output, snapshot and source notes',
    () async {
      await store.saveSummaryDraft(run.id, '草稿');
      final first = await store.saveSummaryEdit(run.id, ' 第一版 ');
      expect(first.body, '第一版');
      expect(await notes.draft('summary-edit:${run.id}'), '');
      final same = await store.saveSummaryEdit(run.id, '第一版');
      expect(same.id, first.id);
      await store.saveSummaryEdit(run.id, '第二版');
      expect((await store.summaryEdits(run.id)).length, 2);
      expect((await notes.run(run.id))!.content, run.content);
      expect((await notes.run(run.id))!.snapshot, run.snapshot);
      expect((await notes.list()).single.body, '原始银狐点子');
      expect((await store.usageTotals()).attempts, 0);
    },
  );
  test(
    'UTF16 limit rejects oversized and empty edits without changing history',
    () async {
      await expectLater(
        store.saveSummaryEdit(run.id, ' '),
        throwsArgumentError,
      );
      await expectLater(
        store.saveSummaryEdit(run.id, '😀' * 32001),
        throwsArgumentError,
      );
      await store.saveSummaryEdit(run.id, '😀' * 32000);
      expect((await store.latestSummaryEdit(run.id))!.body.length, 64000);
    },
  );
  test('only stopped or completed summary runs can be edited', () async {
    final discussion = await seedSummary(notes, book, kind: 'discussion');
    final busy = await seedSummary(notes, book, status: 'running');
    await expectLater(
      store.saveSummaryEdit(discussion.id, 'x'),
      throwsStateError,
    );
    await expectLater(store.saveSummaryEdit(busy.id, 'x'), throwsStateError);
    await expectLater(store.saveSummaryEdit(999999, 'x'), throwsStateError);
    expect(await store.summaryEdits(run.id), isEmpty);
  });
  test('history cursors return bounded nonoverlapping previews', () async {
    for (var i = 0; i < 43; i++) {
      await store.saveSummaryEdit(run.id, '整理 $i ${'狐' * 400}');
    }
    final a = await store.summaryEdits(run.id);
    final b = await store.summaryEdits(run.id, before: a.last.id);
    final c = await store.summaryEdits(run.id, before: b.last.id);
    expect([a.length, b.length, c.length], [20, 20, 3]);
    expect(
      {
        ...a.map((e) => e.id),
        ...b.map((e) => e.id),
        ...c.map((e) => e.id),
      }.length,
      43,
    );
    expect(a.every((e) => e.preview.length <= 200), true);
  });
  test(
    'drafts deduplicate saved content and reject orphan or oversized writes',
    () async {
      await store.saveSummaryDraft(run.id, '');
      expect(await store.summaryDraft(run.id), '');
      await store.saveSummaryDraft(run.id, '草稿');
      expect(await notes.draft('summary-edit:${run.id}'), '草稿');
      await store.saveSummaryDraft(run.id, run.content);
      expect(await notes.draft('summary-edit:${run.id}'), '');
      await store.saveSummaryEdit(run.id, '已存');
      await store.saveSummaryDraft(run.id, '已存');
      expect(await notes.draft('summary-edit:${run.id}'), '');
      await expectLater(store.saveSummaryDraft(999999, 'x'), throwsStateError);
      await expectLater(
        store.saveSummaryDraft(run.id, 'x' * 64001),
        throwsArgumentError,
      );
    },
  );
  test(
    'Markdown and JSON exports include manual history and original snapshots',
    () async {
      final work = await Directory.systemTemp.createTemp(
        'bandu-summary-export-test-',
      );
      try {
        await store.saveSummaryEdit(run.id, '人工整理稿');
        final md = await exportIdeas(store, Directory('${work.path}/md'));
        expect(await md.readAsString(), contains('人工整理稿'));
        expect(await md.readAsString(), contains('原始银狐点子'));
        final json = await exportIdeas(
          store,
          Directory('${work.path}/json'),
          json: true,
        );
        final map = jsonDecode(await json.readAsString()) as Map;
        expect((map['summaryEdits'] as List).single['body'], '人工整理稿');
        expect((map['runs'] as List).single['content'], 'AI 原稿');
        expect((map['ideas'] as List).single['body'], '原始银狐点子');
      } finally {
        await work.delete(recursive: true);
      }
    },
  );
  test('permanent book purge removes revisions and named drafts', () async {
    final root = await Directory.systemTemp.createTemp('bandu-summary-purge-');
    try {
      await store.saveSummaryEdit(run.id, '整理稿');
      await store.saveSummaryDraft(run.id, '未完草稿');
      final shelf = ShelfRepository(store, root);
      await shelf.trash(book, true);
      await shelf.purge(book);
      expect(await store.summaryEdits(run.id), isEmpty);
      expect(await notes.draft('summary-edit:${run.id}'), '');
    } finally {
      await root.delete(recursive: true);
    }
  });
  test(
    'complete backup preserves original, manual revision and draft',
    () async {
      final root = await Directory.systemTemp.createTemp(
        'bandu-summary-backup-',
      );
      ReaderStore? copy;
      try {
        final source = File('${root.path}/originals/source.txt');
        await source.parent.create(recursive: true);
        await source.writeAsString('原文');
        await store.customStatement('UPDATE books SET path=? WHERE id=?', [
          source.path,
          book,
        ]);
        await store.saveSummaryEdit(run.id, '已整理');
        await store.saveSummaryDraft(run.id, '整理中');
        final backup = LibraryBackup(store, root, root);
        final preview = await backup.inspect(
          await backup.create(Directory('${root.path}/work')),
        );
        copy = ReaderStore(File('${preview.directory}/reader.sqlite'));
        expect((await copy.latestSummaryEdit(run.id))!.body, '已整理');
        expect(
          await IdeaRepository(copy).draft('summary-edit:${run.id}'),
          '整理中',
        );
        expect((await IdeaRepository(copy).run(run.id))!.content, 'AI 原稿');
      } finally {
        await copy?.close();
        await root.delete(recursive: true);
      }
    },
  );
}
