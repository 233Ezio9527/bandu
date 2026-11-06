import 'dart:convert';

import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/ideas/repository.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late ReaderStore store;
  late IdeaRepository repository;
  late int book;
  setUp(() async {
    store = ReaderStore.forTest(NativeDatabase.memory());
    repository = IdeaRepository(store);
    book = await store.addBook('银狐', '/synthetic.txt');
  });
  tearDown(() async {
    await store.close();
  });
  test('editing preserves chronological old text, title and tags without mutating existing snapshots', () async {
    final note = await repository.add(book, '原始猜想', ['种族'], title: '银狐是谁');
    final snapshot = jsonEncode(note.snapshot());
    final run = await repository.createRun(
      bookId: book,
      ideaId: note.id,
      kind: 'discussion',
      question: '讨论',
      snapshot: jsonEncode({
        'notes': [note.snapshot()],
      }),
      settings: '{}',
      model: 'offline',
    );
    expect(ideaRunUsesCurrentNote(run, note), true);
    await repository.edit(
      note.id,
      title: '狐狸的来源',
      body: '更新后的猜想',
      tags: ['线索'],
    );
    final updated = (await repository.byId(note.id))!;
    expect(updated.title, '狐狸的来源');
    expect(updated.body, '更新后的猜想');
    expect(updated.tags, ['线索']);
    expect(updated.updated, isNotEmpty);
    expect(ideaRunUsesCurrentNote(run, updated), false);
    expect((await repository.run(run.id))!.snapshot, run.snapshot);
    final revisions = await repository.revisions(note.id);
    expect(revisions.single['body'], '原始猜想');
    expect(revisions.single['title'], '银狐是谁');
    expect(jsonDecode(revisions.single['tags']! as String), ['种族']);
    expect(jsonEncode(note.snapshot()), snapshot);
    await repository.edit(
      note.id,
      title: updated.title,
      body: updated.body,
      tags: updated.tags,
    );
    expect((await repository.revisions(note.id)).length, 1);
    await repository.updateTags(note.id, ['人物']);
    expect((await repository.revisions(note.id)).length, 2);
    expect((await store.usageTotals()).attempts, 0);
  });
  test('archive, restore and favorites compose with literal title search and keyset pages', () async {
    for (var n = 0; n < 23; n++) {
      await repository.add(book, '第 $n 条', [
        '线索',
      ], title: n == 10 ? '100%_真实' : '标题 $n');
    }
    final found = (await repository.list(query: '100%_')).single;
    await repository.favorite(found.id, true);
    expect((await repository.list(favoritesOnly: true)).single.id, found.id);
    await repository.archive(found.id, true);
    expect(await repository.list(query: '100%_'), isEmpty);
    expect(
      (await repository.list(deleted: true, favoritesOnly: true)).single.id,
      found.id,
    );
    await expectLater(
      repository.edit(found.id, title: '', body: '误改', tags: []),
      throwsStateError,
    );
    await repository.archive(found.id, false);
    expect((await repository.list(query: '100%_')).single.body, '第 10 条');
    final first = await repository.list(),
        second = await repository.list(
          before: (await repository.list()).last.id,
        );
    expect(first.length, 20);
    expect(second.length, 3);
    expect({...first.map((n) => n.id), ...second.map((n) => n.id)}.length, 23);
  });
  test(
    'revision pagination remains bounded and validates edits transactionally',
    () async {
      final note = await repository.add(book, '最初', [], title: '标题');
      for (var n = 0; n < 24; n++) {
        await repository.edit(
          note.id,
          title: '第 $n 版',
          body: '正文 $n',
          tags: ['标签$n'],
        );
      }
      final first = await repository.revisions(note.id),
          second = await repository.revisions(
            note.id,
            before: (await repository.revisions(note.id)).last['id']! as int,
          );
      expect(first.length, 20);
      expect(second.length, 4);
      expect(second.last['body'], '最初');
      await expectLater(
        repository.edit(note.id, title: 'x' * 121, body: '错误', tags: []),
        throwsStateError,
      );
      await expectLater(
        repository.edit(note.id, title: '', body: '  ', tags: []),
        throwsStateError,
      );
      expect((await repository.byId(note.id))!.body, '正文 23');
      expect((await repository.revisions(note.id)).length, 20);
    },
  );
}
