import 'dart:io';

import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/schema_version.dart';
import 'package:bandu_reader/ideas/repository.dart';
import 'package:drift/drift.dart' show Variable;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart' as sqlite;

import 'helpers/report_access_fixture.dart';

void main() {
  late ReaderStore store;
  late AiRepository ai;
  late int book, other;
  late AiExplanation origin;
  const profile = ApiProfile(
    id: 'offline',
    name: '离线',
    baseUrl: 'https://example.invalid',
    model: 'synthetic',
  );
  setUp(() async {
    store = ReaderStore.forTest(NativeDatabase.memory());
    ai = AiRepository(store);
    book = await store.addBook('合成甲书', '/synthetic-a.txt');
    other = await store.addBook('合成乙书', '/synthetic-b.txt');
    await store.addBlocks(book, [const TextBlock(0, 0, '原文不可变，点子要保留。')]);
    origin = (await ai.create(
      await store.selection(book, 0, 6),
      profile,
      const CompanionSettings(),
    )).update(content: '原 AI 正文', status: 'complete');
    await ai.save(origin);
  });
  tearDown(() => store.close());

  Future<void> marker(String kind, int row, int owner) => store.customStatement(
    'INSERT INTO removed_generated(kind,row_id,book_id,preview_sha256,payload_bytes,removed) VALUES(?,?,?,?,?,?)',
    [kind, row, owner, 'a' * 64, 17, '2026-10-19T00:00:00Z'],
  );

  test('cleanup identity requires a cleared matching owner and blocks stale AI writes without deleting the idea', () async {
    final notes = IdeaRepository(store);
    final note = await notes.add(
      book,
      '自己的点子',
      [],
      explanationId: origin.id,
      excerpt: '用户保存的旧片段',
    );
    await expectLater(
      marker('explanation', origin.id, book),
      throwsA(isA<Exception>()),
    );
    await ai.save(origin.update(content: '', status: 'paused', error: '已手动清理'));
    await expectLater(
      marker('explanation', origin.id, other),
      throwsA(isA<Exception>()),
    );
    await marker('explanation', origin.id, book);
    expect(await store.generatedRemoved('explanation', origin.id), true);
    await expectLater(
      store.requireGeneratedAvailable('explanation', origin.id),
      throwsStateError,
    );
    await expectLater(ai.save(origin), throwsA(isA<Exception>()));
    await expectLater(
      store.customStatement('UPDATE ai_explanations SET book_id=? WHERE id=?', [
        other,
        origin.id,
      ]),
      throwsA(predicate<Object>((error) => error.toString().contains('迟到写入'))),
    );
    await expectLater(
      store.customStatement('UPDATE ai_explanations SET status=? WHERE id=?', [
        'running',
        origin.id,
      ]),
      throwsA(isA<Exception>()),
    );
    await expectLater(
      store.customStatement('DELETE FROM ai_explanations WHERE id=?', [
        origin.id,
      ]),
      throwsA(isA<Exception>()),
    );
    final kept = (await notes.byId(note.id))!;
    expect(kept.body, '自己的点子');
    expect(kept.excerpt, '用户保存的旧片段');
    expect(kept.explanationId, origin.id);
    expect((await ai.byId(origin.id))!.content, isEmpty);
    expect(await store.generatedRemoved('explanation', origin.id), true);
    expect((await store.usageTotals()).attempts, 0);
  });

  test('kind identities remain distinct and manual summary edits survive late-output rejection', () async {
    final notes = IdeaRepository(store);
    final run = await notes.createRun(
      bookId: book,
      kind: 'summary',
      question: '',
      snapshot: '{}',
      settings: '{}',
      model: 'synthetic',
    );
    await notes.output(run.id, '', 'paused', '已手动清理', null);
    await marker('idea_run', run.id, book);
    expect(await store.generatedRemoved('explanation', origin.id), false);
    await store.requireGeneratedAvailable('explanation', origin.id);
    await expectLater(
      notes.output(run.id, '迟到正文', 'complete', '', 3),
      throwsA(isA<Exception>()),
    );
    final edit = await store.saveSummaryEdit(run.id, '自己的整理稿');
    await store.saveSummaryDraft(run.id, '尚未保存的用户草稿');
    expect((await store.summaryEdit(edit.id))!.body, '自己的整理稿');
    expect(await store.summaryDraft(run.id), '尚未保存的用户草稿');
    expect((await notes.run(run.id))!.content, isEmpty);
  });

  test(
    'failed cleanup transaction restores both payload and availability',
    () async {
      await expectLater(
        store.transaction(() async {
          await ai.save(origin.update(content: '', status: 'paused'));
          await marker('explanation', origin.id, book);
          throw StateError('合成提交失败');
        }),
        throwsStateError,
      );
      expect((await ai.byId(origin.id))!.content, '原 AI 正文');
      expect(await store.generatedRemoved('explanation', origin.id), false);
      await store.requireGeneratedAvailable('explanation', origin.id);
      await ai.save(origin.update(content: '仍可正常写入', status: 'complete'));
      expect((await ai.byId(origin.id))!.content, '仍可正常写入');
    },
  );

  test('invalid or mutable removal identities are rejected and ordinary entity deletion removes its marker', () async {
    await expectLater(
      store.generatedRemoved('unknown', origin.id),
      throwsArgumentError,
    );
    await expectLater(
      store.generatedRemoved('explanation', 0),
      throwsArgumentError,
    );
    await expectLater(
      marker('unknown', origin.id, book),
      throwsA(isA<Exception>()),
    );
    await expectLater(
      marker('explanation', 999, book),
      throwsA(isA<Exception>()),
    );
    await ai.save(origin.update(content: '', status: 'paused'));
    await marker('explanation', origin.id, book);
    await expectLater(
      store.customStatement(
        'UPDATE removed_generated SET book_id=? WHERE kind=? AND row_id=?',
        [other, 'explanation', origin.id],
      ),
      throwsA(isA<Exception>()),
    );
    await store.customStatement('DELETE FROM ai_explanations WHERE id=?', [
      origin.id,
    ]);
    expect(await store.generatedRemoved('explanation', origin.id), false);
    expect(await store.customSelect('PRAGMA foreign_key_check').get(), isEmpty);
  });

  test('analysis and report cleanup markers protect summaries, parsed payloads and source identities', () async {
    final fixture = await seedReportAccessFixture(store);
    final row = await store
        .customSelect(
          'SELECT id,segment_id FROM analysis_outputs ORDER BY id DESC LIMIT 1',
        )
        .getSingle();
    final output = row.read<int>('id');
    await expectLater(
      marker('analysis_output', output, fixture.book),
      throwsA(isA<Exception>()),
    );
    await store.customStatement(
      "UPDATE analysis_outputs SET content='',summary='',status='paused' WHERE id=?",
      [output],
    );
    await expectLater(
      marker('analysis_output', output, fixture.book),
      throwsA(isA<Exception>()),
    );
    await store.removeAnalysisOutputIndex(output);
    await marker('analysis_output', output, fixture.book);
    await expectLater(
      store.customStatement(
        'UPDATE analysis_outputs SET summary=? WHERE id=?',
        ['迟到摘要', output],
      ),
      throwsA(isA<Exception>()),
    );
    await expectLater(
      store.customStatement(
        'UPDATE analysis_outputs SET source_json=? WHERE id=?',
        ['{}', output],
      ),
      throwsA(isA<Exception>()),
    );

    final report = await store.customInsert(
      "INSERT INTO reports(book_id,revision,dependency,settings_json,focus,status,created,updated) VALUES(?,0,'fixture','{}','','paused','now','now')",
      variables: [Variable(fixture.book)],
    );
    final node = await store.customInsert(
      "INSERT INTO report_nodes(report_id,level,ordinal,status) VALUES(?,0,0,'failed')",
      variables: [Variable(report)],
    );
    final version = await store.customInsert(
      "INSERT INTO report_versions(node_id,status,content,parsed_json,profile_json,created,updated) VALUES(?,'paused','','{}','{}','now','now')",
      variables: [Variable(node)],
    );
    await expectLater(
      marker('report_version', version, book),
      throwsA(isA<Exception>()),
    );
    await marker('report_version', version, fixture.book);
    await expectLater(
      store.customStatement(
        'UPDATE report_versions SET parsed_json=? WHERE id=?',
        ['{"brief":"迟到正文"}', version],
      ),
      throwsA(isA<Exception>()),
    );
    await expectLater(
      store.requireGeneratedAvailable('analysis_output', output),
      throwsStateError,
    );
    await expectLater(
      store.requireGeneratedAvailable('report_version', version),
      throwsStateError,
    );
    expect(await store.customSelect('PRAGMA foreign_key_check').get(), isEmpty);
  });

  test('reopening replaces a tampered known guard and subsequent ordinary reopen does not rewrite schema', () async {
    final root = await Directory.systemTemp.createTemp('bandu-removal-guard-');
    final file = File('${root.path}/reader.sqlite');
    ReaderStore? disk;
    try {
      disk = ReaderStore(file);
      final owner = await disk.addBook('清理保护合成书', '/synthetic/guard.txt');
      await disk.addBlocks(owner, [const TextBlock(0, 0, '桥边原文。')]);
      final repository = AiRepository(disk);
      final answer = await repository.create(
        await disk.selection(owner, 0, 5),
        profile,
        const CompanionSettings(),
      );
      await repository.save(answer.update(content: '', status: 'paused'));
      await disk.customStatement(
        'INSERT INTO removed_generated(kind,row_id,book_id,preview_sha256,payload_bytes,removed) VALUES(?,?,?,?,?,?)',
        ['explanation', answer.id, owner, 'b' * 64, 12, '2026-10-23T00:00:00Z'],
      );
      await disk.close();
      disk = null;
      final raw = sqlite.sqlite3.open(file.path);
      try {
        raw.execute('DROP TRIGGER removed_explanation_write');
        raw.execute(
          'CREATE TRIGGER removed_explanation_write BEFORE UPDATE ON ai_explanations BEGIN SELECT 1; END',
        );
        expect(
          raw
              .select(
                "SELECT sql FROM sqlite_master WHERE name='removed_explanation_write'",
              )
              .single['sql'],
          contains('SELECT 1'),
        );
      } finally {
        raw.close();
      }

      disk = ReaderStore(file);
      expect(await disk.generatedRemoved('explanation', answer.id), true);
      final installed =
          (await disk
                  .customSelect(
                    "SELECT sql FROM sqlite_master WHERE name='removed_explanation_write'",
                  )
                  .getSingle())
              .read<String>('sql');
      expect(installed, contains('RAISE(ABORT'));
      expect(installed, contains('已清理的成果不能被迟到写入恢复'));
      await expectLater(
        AiRepository(disk)
            .save(answer.update(content: '迟到正文', status: 'complete')),
        throwsA(isA<Exception>()),
      );
      expect((await AiRepository(disk).byId(answer.id))!.content, isEmpty);
      final schema =
          (await disk.customSelect('PRAGMA schema_version').getSingle())
              .data
              .values
              .single;
      await disk.close();
      disk = null;

      disk = ReaderStore(file);
      expect(await disk.generatedRemoved('explanation', answer.id), true);
      expect(
        (await disk.customSelect('PRAGMA schema_version').getSingle())
            .data
            .values
            .single,
        schema,
      );
      await expectLater(
        disk.customStatement('UPDATE ai_explanations SET source=? WHERE id=?', [
          '替换旧出处',
          answer.id,
        ]),
        throwsA(isA<Exception>()),
      );
      expect(
        await disk.customSelect('PRAGMA foreign_key_check').get(),
        isEmpty,
      );
    } finally {
      await disk?.close();
      if (root.parent.absolute.path != Directory.systemTemp.absolute.path ||
          !root.uri.pathSegments
              .where((part) => part.isNotEmpty)
              .last
              .startsWith('bandu-removal-guard-')) {
        throw StateError('Unexpected guard fixture');
      }
      await root.delete(recursive: true);
    }
  });

  test('schema 29 upgrades without changing user notes or inventing cleanup records', () async {
    final root = await Directory.systemTemp.createTemp('bandu-removal-v30-');
    final file = File('${root.path}/reader.sqlite');
    var disk = ReaderStore(file);
    try {
      final id = await disk.addBook('旧点子书', '/synthetic/old.txt');
      final note = await IdeaRepository(disk).add(id, '旧点子原样保留', ['标签']);
      await disk.close();
      final db = sqlite.sqlite3.open(file.path);
      try {
        final triggers = db.select(
          "SELECT name FROM sqlite_master WHERE type='trigger' AND name LIKE 'removed_%'",
        );
        for (final row in triggers) {
          final name = row['name'] as String;
          if (!RegExp(r'^[a-z_]+$').hasMatch(name)) {
            throw StateError('Unexpected trigger');
          }
          db.execute('DROP TRIGGER "$name"');
        }
        db.execute('DROP TABLE removed_generated');
        db.execute('DROP TABLE removed_sources');
        db.execute('PRAGMA user_version=29');
      } finally {
        db.close();
      }
      disk = ReaderStore(file);
      final kept = (await IdeaRepository(disk).byId(note.id))!;
      expect(disk.schemaVersion, readerSchemaVersion);
      expect(kept.body, '旧点子原样保留');
      expect(kept.tags, ['标签']);
      expect(
        await disk.customSelect('SELECT * FROM removed_generated').get(),
        isEmpty,
      );
      expect(
        await disk.customSelect('SELECT * FROM removed_sources').get(),
        isEmpty,
      );
    } finally {
      await disk.close();
      if (root.parent.absolute.path != Directory.systemTemp.absolute.path ||
          !root.path.contains('bandu-removal-v30-')) {
        throw StateError('Unexpected fixture');
      }
      await root.delete(recursive: true);
    }
  });
}
